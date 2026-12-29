import Foundation

/// Match a disk snapshot against persisted row identities, including hard
/// links, filename swaps and renames. No player commands or filesystem writes occur here.
struct SeriesReconciliation {
    private(set) var rows: [QueueItem] = []
    private(set) var removed: Set<UUID> = []
    private(set) var inserted: Set<UUID> = []
    private(set) var invalidated: Set<UUID> = []
    private(set) var needsProbe: Set<UUID> = []
    private(set) var renames: [UUID: (old: URL, new: URL)] = [:]
    private(set) var seededSelection: UUID?
    private(set) var seededResume: UUID?

    struct Relocation {
        let from: URL
        let to: URL
        let userSelected: Bool

        func newPath(for old: URL) -> String {
            let root = from.standardizedFileURL.path
            let path = old.standardizedFileURL.path
            let prefix = root.hasSuffix("/") ? root : root + "/"
            guard path.hasPrefix(prefix) else { return path }
            return to.standardizedFileURL.appendingPathComponent(String(path.dropFirst(prefix.count))).path
        }
    }

    // v1 stored a transient device number and included ctime in content stamps.
    // A matching inode, birth time and payload stamp lets old histories survive a remount.
    private static func objectPart(_ id: String) -> Substring? {
        guard let separator = id.firstIndex(of: ":") else { return nil }
        return id[id.index(after: separator)...]
    }
    private static func legacyObject(_ id: String?) -> Substring? {
        guard let id, let first = id.split(separator: ":").first, Int(first) != nil else { return nil }
        return objectPart(id)
    }
    static func sameContent(_ old: String?, _ new: String, copied: Bool = false) -> Bool {
        guard let old else { return false }
        if old == new { return true }
        // Write generations are comparable only on the same filesystem object.
        if !copied, old.contains(":g"), new.contains(":g") { return false }
        func payload(_ stamp: String) -> ArraySlice<Substring> {
            stamp.split(separator: ":").dropFirst(stamp.hasPrefix("v2:") || stamp.hasPrefix("v3:") ? 1 : 0).prefix(3)
        }
        return payload(old) == payload(new)
    }

    static func contentChanged(_ old: String?, _ new: String) -> Bool {
        return !sameContent(old, new)
    }

    init?(previous: [QueueItem], snapshot: SeriesDirectorySnapshot, seeds: [String: QueueItem], preferredSeed: UUID?,
          resumeSeeds: [UUID: Int] = [:], relocation: Relocation? = nil) {
        // A restored folder, or a file being downloaded in place, usually has
        // the same ordered identities. No rename or hard-link matching is needed.
        if relocation == nil, previous.count == snapshot.files.count,
           previous.elementsEqual(snapshot.files, by: { $0.url == $1.url && $0.fileID == $1.fileID }) {
            for index in previous.indices where previous[index].modificationStamp != snapshot.files[index].modificationStamp {
                if rows.isEmpty { rows = previous }
                var row = rows[index]
                updateContent(of: &row, to: snapshot.files[index].modificationStamp)
                rows[index] = row
            }
            if rows.isEmpty { return nil }
            return
        }
        let unreadable = snapshot.unreadableSubtrees.union(snapshot.unreadableAliases)
        func isUnavailable(_ path: String) -> Bool {
            if unreadable.contains(path) { return true }
            var parent = path[...]
            while let separator = parent.lastIndex(of: "/") {
                parent = parent[..<separator]
                if unreadable.contains(String(parent)) { return true }
            }
            return false
        }
        let listed = Set(unreadable.isEmpty ? [] : snapshot.files.map { $0.url.path })
        var retained: [QueueItem] = []
        let readable = unreadable.isEmpty ? previous : previous.filter { row in
            let path = row.url.path
            guard !listed.contains(path) else { return true }
            // Inaccessible descendants may no longer resolve through the
            // root alias. Prefer the original enumerated path when possible.
            guard isUnavailable(path) || isUnavailable(row.url.resolvingSymlinksInPath().standardizedFileURL.path) else { return true }
            retained.append(row)
            return false
        }
        let byPath = Dictionary(readable.map { (relocation?.newPath(for: $0.url) ?? $0.url.path, $0) }, uniquingKeysWith: { first, _ in first })
        let byIdentity = Dictionary(grouping: readable.compactMap { row in row.fileID.map { ($0, row) } }, by: { $0.0 })
        let legacy = Dictionary(grouping: readable.compactMap { row in Self.legacyObject(row.fileID).map { ($0, row) } }, by: { $0.0 })
        let unreadableIDs = Set(retained.compactMap(\.fileID))
        func samePathMatch(_ row: QueueItem, _ entry: SeriesDirectoryEntry) -> Bool {
            guard let oldID = row.fileID, let newID = entry.fileID, oldID != newID else { return true }
            guard Self.sameContent(row.modificationStamp, entry.modificationStamp, copied: relocation?.userSelected == true) else { return false }
            if let object = Self.legacyObject(oldID), object == Self.objectPart(newID) { return true }
            return relocation?.userSelected == true && byIdentity[newID] == nil
        }
        // Reserve stable paths first so hard links and swapped filenames keep their own history.
        func lookupPath(_ url: URL) -> String { relocation == nil ? url.path : url.standardizedFileURL.path }
        let reserved = Set(snapshot.files.compactMap { entry in
            byPath[lookupPath(entry.url)].flatMap { samePathMatch($0, entry) ? $0.id : nil }
        })
        var remaining = Set(readable.map(\.id))
        var changed = readable.count != snapshot.files.count
        var resumePriority = Int.max
        for entry in snapshot.files {
            let samePath = byPath[lookupPath(entry.url)]
            var match: QueueItem?
            if let samePath, samePathMatch(samePath, entry) {
                match = samePath
            } else if let identity = entry.fileID, let candidates = byIdentity[identity] {
                // Entries can be hard links. Prefer the unchanged paths before matching a rename.
                match = candidates.first { remaining.contains($0.1.id) && !reserved.contains($0.1.id) }?.1
            }
            if match == nil, let id = entry.fileID, let object = Self.objectPart(id), let candidates = legacy[object] {
                match = candidates.first {
                    remaining.contains($0.1.id) && !reserved.contains($0.1.id) &&
                        Self.sameContent($0.1.modificationStamp, entry.modificationStamp)
                }?.1
            }
            var row: QueueItem
            if let existing = match, remaining.remove(existing.id) != nil {
                row = existing
                let moved = row.url != entry.url
                if moved || row.fileID != entry.fileID || row.modificationStamp != entry.modificationStamp {
                    changed = true
                    if moved { renames[row.id] = (row.url, entry.url) }
                    row.url = entry.url
                    if relocation?.userSelected == true && row.fileID != entry.fileID {
                        row.info = nil
                        needsProbe.insert(row.id)
                    } else {
                        updateContent(of: &row, to: entry.modificationStamp)
                    }
                }
            } else {
                // A new path with the same identity could be a rename out of
                // an unreadable directory. Wait to distinguish it from a hard link.
                if let identity = entry.fileID, unreadableIDs.contains(identity) { continue }
                changed = true
                let candidate = seeds.isEmpty ? nil : seeds[entry.url.standardizedFileURL.path]
                // A different file may have replaced a manual entry just before this scan.
                let seed = candidate.flatMap { row in
                    row.fileID == nil || entry.fileID == nil || row.fileID == entry.fileID ? row : nil
                }
                row = QueueItem(id: UUID(), url: entry.url, info: seed?.info, position: seed?.position ?? 0,
                                externalSubtitle: seed?.externalSubtitle, subtitlesEnabled: seed?.subtitlesEnabled ?? QueueItem.defaultSubtitlesEnabled,
                                subtitleIndex: seed?.subtitleIndex, audioIndex: seed?.audioIndex,
                                wantsRemux: seed?.wantsRemux ?? false,
                                explicitAutomaticAudio: seed?.explicitAutomaticAudio ?? false, watched: seed?.watched ?? false)
                inserted.insert(row.id)
                if let seed, seed.id == preferredSeed { seededSelection = row.id }
                if let seed, let priority = resumeSeeds[seed.id], priority < resumePriority {
                    resumePriority = priority
                    seededResume = row.id
                }
            }
            row.fileID = entry.fileID
            row.modificationStamp = entry.modificationStamp
            rows.append(row)
        }
        if !retained.isEmpty {
            rows.append(contentsOf: retained)
            rows.sort {
                let first = $0.url.path, second = $1.url.path
                let order = first.localizedStandardCompare(second)
                return order == .orderedSame ? first < second : order == .orderedAscending
            }
        }
        removed = remaining
        guard changed || !rows.elementsEqual(previous, by: { $0.id == $1.id }) else { return nil }
    }

    private mutating func updateContent(of row: inout QueueItem, to stamp: String) {
        if Self.contentChanged(row.modificationStamp, stamp) {
            invalidated.insert(row.id)
            row.info = nil
            if row.modificationStamp != nil {
                row.subtitleIndex = nil
                row.audioIndex = nil
            }
        } else if row.modificationStamp != stamp {
            needsProbe.insert(row.id)
            row.info = nil
        }
        row.modificationStamp = stamp
    }
}
