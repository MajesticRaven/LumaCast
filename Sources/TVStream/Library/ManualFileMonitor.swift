import AppKit
import Darwin
import Foundation

/// All manually imported files share one event stream. Directory events only trigger checks
/// for tracked rows; a busy download directory never causes a library-wide enumeration.
final class ManualFileMonitor: @unchecked Sendable {
    struct Entry: Equatable, Sendable {
        let id: UUID
        let url: URL
        let bookmark: Data?
        let availability: QueueItem.Availability
        let identity: String?
        let modificationStamp: String?
        init(_ row: QueueItem) {
            id = row.id
            url = row.url
            bookmark = row.bookmark
            availability = row.availability
            identity = row.fileID
            modificationStamp = row.modificationStamp
        }
    }
    enum Change: Sendable {
        case identified(String, stamp: String)
        case moved(URL, Data?, String, stamp: String)
        case missing, offline
        case replaced(String, Data?)
    }
    struct Update: Sendable {
        let entry: Entry
        let change: Change
    }

    private struct Directory {
        let url: URL
        let volume: String
        let device: dev_t
        let local: Bool
    }

    private let queue = DispatchQueue(label: "local.lumacast.manual-files", qos: .utility)
    private let deliver: @MainActor @Sendable ([Update]) -> Void
    private var entries: [UUID: Entry] = [:]
    private var byParent: [String: [UUID]] = [:]
    private var byPath: [String: [UUID]] = [:]
    private var stream: DirectoryEventStream?
    private var restartStream = false
    private var roots: Set<String> = []
    private var parentPaths: [String: [String]] = [:]
    private var fallback: [String: DispatchSourceFileSystemObject] = [:]
    private var uncoveredParents: Set<String> = []
    private var lastActivationRefresh = Date.distantPast
    private var refreshAll = false
    private var refreshWork: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []
    private var stopped = false

    init(deliver: @escaping @MainActor @Sendable ([Update]) -> Void) {
        self.deliver = deliver
        let center = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                      NSWorkspace.didRenameVolumeNotification, NSWorkspace.didWakeNotification] {
            observers.append(center.addObserver(forName: event, object: nil, queue: nil) { [weak self] _ in self?.refresh() })
        }
    }

    deinit {
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    func update(_ rows: [Entry]) {
        queue.async { [self] in
            guard !stopped else { return }
            let added = rows.filter { entries[$0.id] != $0 }
            if rows.count != entries.count || added.contains(where: { entries[$0.id]?.url != $0.url }) {
                let previousParents = Set(byParent.keys)
                entries = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
                byParent = Dictionary(grouping: rows) { $0.url.deletingLastPathComponent().standardizedFileURL.path }.mapValues { $0.map(\.id) }
                byPath = Dictionary(grouping: rows) { $0.url.standardizedFileURL.path }.mapValues { $0.map(\.id) }
                if Set(byParent.keys) != previousParents { configureEvents() }
            } else {
                for row in added { entries[row.id] = row }
            }
            scan(added)
        }
    }

    func refresh(_ id: UUID) {
        queue.async { [self] in
            if !stopped, let entry = entries[id] { scan([entry]) }
        }
    }

    func refresh(afterActivation: Bool = false) {
        queue.async { [self] in
            guard !stopped else { return }
            if afterActivation {
                guard !uncoveredParents.isEmpty, Date().timeIntervalSince(lastActivationRefresh) >= 4 else { return }
            } else { refreshAll = true }
            guard refreshWork == nil else { return }
            let job = DispatchWorkItem { [weak self] in
                guard let self, !stopped else { return }
                refreshWork = nil
                let all = refreshAll
                refreshAll = false
                lastActivationRefresh = Date()
                // Include parents that regained coverage on this pass. Then their
                // subscription owns subsequent changes until an explicit recovery.
                let previous = uncoveredParents
                configureEvents()
                if all { scan(Array(entries.values)) }
                else { scan(previous.union(uncoveredParents).flatMap { self.byParent[$0] ?? [] }.compactMap { self.entries[$0] }) }
            }
            refreshWork = job
            queue.asyncAfter(deadline: .now() + 0.25, execute: job)
        }
    }

    func stop() {
        queue.async { [self] in
            stopped = true
            refreshWork?.cancel()
            refreshWork = nil
            stream = nil
            for source in fallback.values { source.cancel() }
            fallback.removeAll()
            entries.removeAll()
            byParent.removeAll()
            byPath.removeAll()
        }
    }

    private func configureEvents() {
        var watch = Set<String>()
        var indexed: [String: [String]] = [:]
        for path in byParent.keys {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            if let location = Self.directory(containing: url), location.local, location.url.path == path,
               let resolved = realpath(location.url.path, nil) {
                let canonical = String(cString: resolved)
                free(resolved)
                watch.insert(canonical)
                indexed[canonical, default: []].append(path)
                if path != canonical { indexed[path, default: []].append(path) }
            }
        }
        parentPaths = indexed
        if roots != watch || restartStream || (stream == nil && !watch.isEmpty) {
            restartStream = false
            roots = watch
            installStream(watching: watch)
        }
        uncoveredParents = stream == nil ? Set(byParent.keys) : Set(byParent.keys).subtracting(indexed.values.flatMap { $0 })
        configureFallback(for: stream == nil ? watch : [])
    }

    private func installStream(watching watch: Set<String>) {
        stream = DirectoryEventStream(localRoots: Array(watch), queue: queue, itemPaths: true) { [weak self] dirty, full in
            guard let self, !self.stopped else { return }
            if full {
                // A changed root or dropped event can invalidate an otherwise live stream.
                // Reinstall it before the confirming full scan.
                self.restartStream = true
                self.refresh()
                return
            }
            // FSEvents reports canonical paths, including /private for /tmp aliases.
            var affected = Set<UUID>()
            for path in dirty {
                for parent in self.parentPaths[path] ?? [] {
                    affected.formUnion(self.byParent[parent] ?? [])
                }
                let file = path as NSString
                for parent in self.parentPaths[file.deletingLastPathComponent] ?? [] {
                    let original = (parent as NSString).appendingPathComponent(file.lastPathComponent)
                    affected.formUnion(self.byPath[original] ?? [])
                }
            }
            self.scan(affected.compactMap { self.entries[$0] })
        }
    }

    private func configureFallback(for directories: Set<String>) {
        for path in Array(fallback.keys) where !directories.contains(path) {
            fallback.removeValue(forKey: path)?.cancel()
        }
        for path in directories where fallback[path] == nil {
            guard SeriesWatchBudget.shared.reserve() else { break }
            let fd = open(path, O_EVTONLY | O_CLOEXEC | O_DIRECTORY)
            guard fd >= 0 else { SeriesWatchBudget.shared.release(); continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                eventMask: [.write, .rename, .delete, .revoke, .attrib, .link], queue: queue)
            source.setEventHandler { [weak self] in
                guard let self, !stopped else { return }
                if let flags = fallback[path]?.data, !flags.intersection([.rename, .delete, .revoke]).isEmpty {
                    fallback.removeValue(forKey: path)?.cancel()
                    refresh()
                } else { scan((parentPaths[path] ?? []).flatMap { self.byParent[$0] ?? [] }.compactMap { self.entries[$0] }) }
            }
            source.setCancelHandler { close(fd); SeriesWatchBudget.shared.release() }
            fallback[path] = source
            source.resume()
        }
    }

    private func scan(_ rows: [Entry]) {
        guard !rows.isEmpty else { return }
        var changes: [Update] = []
        for (parent, group) in Dictionary(grouping: rows, by: { $0.url.deletingLastPathComponent().standardizedFileURL }) {
            // An inaccessible or unmounted volume is not evidence of a deletion.
            guard let directory = Self.directory(containing: parent) else {
                for row in group where row.availability != .offline { changes.append(Update(entry: row, change: .offline)) }
                continue
            }
            for row in group {
                if let change = Self.inspect(row, directory: directory) { changes.append(Update(entry: row, change: change)) }
            }
        }
        if !changes.isEmpty {
            let result = changes
            Task { @MainActor [deliver] in deliver(result) }
        }
    }

    /// A missing directory on a mounted disk can be checked against a surviving ancestor.
    /// Never cross /Volumes/<mount> onto the boot disk when the device is unplugged.
    private static func directory(containing parent: URL) -> Directory? {
        let components = parent.pathComponents
        let mount = components.count > 2 && components[1] == "Volumes" ? "/Volumes/" + components[2] : nil
        var url = parent
        var s = stat()
        while stat(url.path, &s) != 0 {
            guard errno == ENOENT, url.path != "/", url.path != mount else { return nil }
            url.deleteLastPathComponent()
        }
        guard (s.st_mode & S_IFMT) == S_IFDIR, access(url.path, R_OK | X_OK) == 0,
              let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .volumeUUIDStringKey, .volumeURLKey]),
              let local = values.volumeIsLocal, let volume = values.volumeUUIDString?.lowercased(), UUID(uuidString: volume) != nil,
              mount == nil || values.volume?.path == mount else { return nil }
        // For a remote share require a successful directory read on its exact parent.
        // Some disconnected clients report ENOENT for children while serving cached attributes.
        if !local {
            guard url == parent, let listing = opendir(url.path) else { return nil }
            errno = 0
            let readable = readdir(listing) != nil || errno == 0
            closedir(listing)
            if !readable { return nil }
        }
        return Directory(url: url, volume: volume, device: s.st_dev, local: local)
    }

    private static func identity(_ s: stat, in directory: Directory) -> String? {
        guard (s.st_mode & S_IFMT) == S_IFREG, s.st_dev == directory.device else { return nil }
        return "\(directory.volume):\(s.st_ino):\(s.st_birthtimespec.tv_sec):\(s.st_birthtimespec.tv_nsec)"
    }

    struct ImportIdentities {
        private var directories: [URL: Directory] = [:]
        mutating func revision(at file: URL) -> (identity: String?, stamp: String?) {
            let parent = file.deletingLastPathComponent()
            guard let volume = directories[parent] ?? ManualFileMonitor.directory(containing: parent) else { return (nil, nil) }
            directories[parent] = volume
            var s = stat()
            guard stat(file.path, &s) == 0, let id = ManualFileMonitor.identity(s, in: volume) else { return (nil, nil) }
            return (id, SeriesDirectoryEntry.stamp(at: file, attributes: s))
        }
    }

    static func identity(at url: URL) -> String? {
        var s = stat()
        guard stat(url.path, &s) == 0, let directory = directory(containing: url.deletingLastPathComponent()) else { return nil }
        return identity(s, in: directory)
    }

    static func bookmarkBirthDiffers(_ data: Data, at url: URL) -> Bool {
        var s = stat()
        guard stat(url.path, &s) == 0,
              let date = URL.resourceValues(forKeys: [.creationDateKey], fromBookmarkData: data)?.creationDate else { return false }
        return birthDiffers(date, from: s)
    }

    private static func birthDiffers(_ date: Date, from s: stat) -> Bool {
        let saved = date.timeIntervalSince1970
        let birth = Double(s.st_birthtimespec.tv_sec) + Double(s.st_birthtimespec.tv_nsec) / 1_000_000_000
        // Legacy whole-second bookmarks cannot distinguish births within that second.
        let tolerance = saved == saved.rounded() ? 1.0 : 0.001
        return abs(saved - birth) > tolerance
    }

    /// Bookmarks can be absent in older libraries. On a supported local filesystem,
    /// resolve the recorded inode and verify its birth time before calling a rename a deletion.
    private enum Location { case present(URL), absent, uncertain }

    private static func locate(_ identity: String, in directory: Directory) -> Location {
        let fields = identity.split(separator: ":")
        var fs = statfs()
        guard directory.local, fields.count == 4, let inode = UInt64(fields[1]),
              statfs(directory.url.path, &fs) == 0 else { return .absent }
        var fsid = fs.f_fsid
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fsgetpath(&path, path.count, &fsid, inode) > 0 else {
            return errno == EACCES || errno == EPERM || errno == EIO || errno == ESTALE ? .uncertain : .absent
        }
        let url = URL(fileURLWithPath: String(cString: path))
        guard let found = Self.identity(at: url) else { return .uncertain }
        return found == identity ? .present(url) : .absent
    }

    private static func inspect(_ row: Entry, directory: Directory) -> Change? {
        let scope = FileAccess(row.url)
        defer { withExtendedLifetime(scope) {} }
        var s = stat()
        let exists = stat(row.url.path, &s) == 0
        guard exists || errno == ENOENT else { return .offline }
        let current = exists ? identity(s, in: directory) : nil
        if exists && current == nil { return nil }
        if let expected = row.identity, expected.split(separator: ":").first.map(String.init) != directory.volume { return .offline }
        if let current, current == row.identity {
            if FileAccess.isInTrash(row.url) { return .missing }
            let revision = SeriesDirectoryEntry.stamp(at: row.url, attributes: s)
            return row.availability == .available && row.modificationStamp == revision ? nil : .identified(current, stamp: revision)
        }
        var knownVolume = row.identity != nil
        if let data = row.bookmark {
            let recorded = URL.resourceValues(forKeys: [.volumeUUIDStringKey, .creationDateKey], fromBookmarkData: data)
            if let volume = recorded?.volumeUUIDString {
                guard volume.lowercased() == directory.volume else { return .offline }
                knownVolume = true
            }
            var target = row.url, bookmark: Data? = data
            _ = FileAccess.resolveBookmark(url: &target, bookmark: &bookmark)
            if target.standardizedFileURL.path != row.url.standardizedFileURL.path {
                if FileAccess.isInTrash(target) {
                    return current.map { .replaced($0, FileAccess.makeBookmark(row.url)) } ?? .missing
                }
                let targetScope = FileAccess(target)
                defer { withExtendedLifetime(targetScope) {} }
                if let found = identity(at: target),
                   row.identity.map({ found == $0 }) ?? !bookmarkBirthDiffers(data, at: target) {
                    guard stat(target.path, &s) == 0 else { return nil }
                    return .moved(target, bookmark, found, stamp: SeriesDirectoryEntry.stamp(at: target, attributes: s))
                }
            }
            if row.identity == nil, let current, let birth = recorded?.creationDate,
               birthDiffers(birth, from: s) {
                return .replaced(current, FileAccess.makeBookmark(row.url))
            }
        }
        if let expected = row.identity {
            switch locate(expected, in: directory) {
            case .present(let target):
                if FileAccess.isInTrash(target) {
                    return current.map { .replaced($0, FileAccess.makeBookmark(row.url)) } ?? .missing
                }
                guard stat(target.path, &s) == 0 else { return nil }
                return .moved(target, FileAccess.makeBookmark(target), expected, stamp: SeriesDirectoryEntry.stamp(at: target, attributes: s))
            case .uncertain: return nil
            case .absent: break
            }
        }
        if FileAccess.isInTrash(row.url) { return .missing }
        if let current {
            // A network client may assign different inode numbers after reconnecting.
            if !directory.local && row.identity != nil { return nil }
            return row.identity == nil ? .identified(current, stamp: SeriesDirectoryEntry.stamp(at: row.url, attributes: s)) : .replaced(current, FileAccess.makeBookmark(row.url))
        }
        guard knownVolume, let mounted = Self.directory(containing: row.url.deletingLastPathComponent()),
              mounted.volume == directory.volume, mounted.device == directory.device else { return nil }
        return .missing
    }
}
