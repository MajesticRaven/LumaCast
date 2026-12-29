import Foundation
import Darwin

// Keep a small time window of file identities while independent directory monitors
// deliver their events. Persist the handoff so quitting between the two scans is safe.
struct LinkedMove: Codable {
    let source: UUID
    let episode: SavedItem
    let wasResume: Bool
    let date: Date

    init(source: UUID, row: QueueItem, wasResume: Bool) {
        self.source = source
        self.wasResume = wasResume
        self.date = Date()
        self.episode = SavedItem(folderID: source, fileID: row.fileID, modificationStamp: row.modificationStamp,
            id: row.id, url: row.url, bookmark: nil, position: row.position, audioIndex: row.audioIndex,
            wantsRemux: row.wantsRemux, externalSubtitle: row.externalSubtitle, subtitlesEnabled: row.subtitlesEnabled,
            subtitleIndex: row.subtitleIndex,
            explicitAutomaticAudio: row.explicitAutomaticAudio, watched: row.watched)
    }

    func relocated(to discovered: QueueItem) -> QueueItem {
        QueueItem(id: episode.id, url: discovered.url, info: discovered.info, position: episode.position,
                  bookmark: discovered.bookmark, externalSubtitle: episode.externalSubtitle,
                  subtitlesEnabled: episode.subtitlesEnabled ?? false, subtitleIndex: episode.subtitleIndex, fileID: discovered.fileID,
                  modificationStamp: discovered.modificationStamp, audioIndex: episode.audioIndex,
                  wantsRemux: episode.wantsRemux ?? false,
                  explicitAutomaticAudio: episode.explicitAutomaticAudio ?? false, watched: episode.watched ?? false)
    }
}

struct LinkedArrival: Codable {
    var source: UUID? = nil
    let sourceID: UUID
    let destination: UUID
    let newID: UUID
    let date: Date
}

@MainActor
final class LinkedMoveHistory {
    private var missing: [String: [LinkedMove]] = [:]
    private(set) var arrivals: [UUID: LinkedArrival] = [:]
    var pendingStop: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var nextExpiry: Date?
    private var moveCount = 0
    var didExpire: ((Set<UUID>) -> Void)?
    nonisolated static let lifetime: TimeInterval = 300
    private static let capacity = 4096

    nonisolated static func isRecent(_ date: Date, at now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince(date)
        return age >= 0 && age < lifetime
    }

    private func scheduleExpiry(for date: Date) {
        let deadline = date.addingTimeInterval(Self.lifetime)
        if let nextExpiry, nextExpiry <= deadline { return }
        expiry?.cancel()
        nextExpiry = deadline
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
            guard !Task.isCancelled, let self else { return }
            expiry = nil
            nextExpiry = nil
            _ = prune()
            let oldestMove = missing.values.lazy.flatMap { $0 }.map(\.date).min()
            let oldestArrival = arrivals.values.lazy.map(\.date).min()
            if let oldest = [oldestMove, oldestArrival].compactMap({ $0 }).min() { scheduleExpiry(for: oldest) }
        }
    }

    @discardableResult
    func prune(at now: Date = Date()) -> Bool {
        var forgotten = Set<UUID>()
        missing = missing.compactMapValues { entries in
            let kept = entries.filter {
                if Self.isRecent($0.date, at: now) { return true }
                forgotten.insert($0.episode.id)
                moveCount -= 1
                return false
            }
            return kept.isEmpty ? nil : kept
        }
        arrivals = arrivals.filter {
            if Self.isRecent($0.value.date, at: now) { return true }
            forgotten.formUnion([$0.key, $0.value.newID])
            return false
        }
        stopUnusedTimer()
        if !forgotten.isEmpty { didExpire?(forgotten) }
        return !forgotten.isEmpty
    }

    // Batch eviction avoids re-sorting on every insertion during a mass delete.
    // When possible, preserve entries with progress or explicit per-film settings.
    private func boundStorage() {
        guard moveCount + arrivals.count > Self.capacity else { return }
        var candidates: [(date: Date, valuable: Bool, source: UUID, key: String?)] = []
        for (key, entries) in missing {
            for move in entries {
                let row = move.episode
                let valuable = move.wasResume || row.position > 0 || row.watched == true || row.audioIndex != nil || row.subtitleIndex != nil ||
                    row.externalSubtitle != nil || row.subtitlesEnabled == true || row.wantsRemux == true || row.explicitAutomaticAudio == true
                candidates.append((move.date, valuable, row.id, key))
            }
        }
        for receipt in arrivals.values { candidates.append((receipt.date, true, receipt.sourceID, nil)) }
        candidates.sort { $0.valuable == $1.valuable ? $0.date < $1.date : !$0.valuable }
        var forgotten = Set<UUID>()
        for candidate in candidates.prefix(candidates.count - Self.capacity + Self.capacity / 16) {
            if let key = candidate.key {
                missing[key]?.removeAll { $0.episode.id == candidate.source }
                if missing[key]?.isEmpty == true { missing[key] = nil }
                moveCount -= 1
            } else if let receipt = arrivals.removeValue(forKey: candidate.source) {
                forgotten.insert(receipt.newID)
            }
            forgotten.insert(candidate.source)
        }
        if !forgotten.isEmpty { didExpire?(forgotten) }
    }

    func add(_ move: LinkedMove) {
        guard let key = move.episode.fileID else { return }
        if let index = missing[key]?.firstIndex(where: { $0.episode.id == move.episode.id }) {
            missing[key]?[index] = move
        } else {
            missing[key, default: []].append(move)
            moveCount += 1
        }
        boundStorage()
        scheduleExpiry(for: move.date)
    }
    func take(_ row: QueueItem, in destination: UUID, eligible: (UUID) -> Bool) -> LinkedMove? {
        guard let key = row.fileID, let entries = missing[key] else { return nil }
        let now = Date()
        let possible = entries.filter {
            Self.isRecent($0.date, at: now) && eligible($0.source) && ($0.source == destination || $0.episode.url.standardizedFileURL != row.url.standardizedFileURL) &&
                SeriesReconciliation.sameContent($0.episode.modificationStamp, row.modificationStamp ?? "")
        }
        guard possible.count == 1, let move = possible.first else { return nil }
        missing[key]?.removeAll { $0.episode.id == move.episode.id }
        moveCount -= 1
        if missing[key]?.isEmpty == true { missing[key] = nil }
        stopUnusedTimer()
        return move
    }

    private func stopUnusedTimer() {
        guard moveCount == 0, arrivals.isEmpty else { return }
        expiry?.cancel()
        expiry = nil
        nextExpiry = nil
    }
    @discardableResult
    func removeReceipt(_ source: UUID) -> LinkedArrival? {
        let result = arrivals.removeValue(forKey: source)
        stopUnusedTimer()
        return result
    }
    func note(_ receipt: LinkedArrival) {
        arrivals[receipt.sourceID] = receipt
        boundStorage()
        scheduleExpiry(for: receipt.date)
    }
    func snapshot() -> [LinkedMove]? {
        prune()
        return missing.isEmpty ? nil : missing.values.flatMap { $0 }
    }
    @discardableResult
    func restore(_ saved: [LinkedMove], arrivals savedArrivals: [LinkedArrival], folderIDs: Set<UUID>) -> Bool {
        let now = Date()
        var forgotten = Set<UUID>()
        for entry in saved {
            if folderIDs.contains(entry.source), entry.episode.fileID != nil, Self.isRecent(entry.date, at: now) { add(entry) }
            else { forgotten.insert(entry.episode.id) }
        }
        for entry in savedArrivals {
            if folderIDs.contains(entry.destination), Self.isRecent(entry.date, at: now) { note(entry) }
            else { forgotten.formUnion([entry.sourceID, entry.newID]) }
        }
        if !forgotten.isEmpty { didExpire?(forgotten) }
        return !forgotten.isEmpty || moveCount != saved.count || arrivals.count != savedArrivals.count
    }

    func discard(folder: UUID) {
        var forgotten = Set<UUID>()
        missing = missing.compactMapValues { entries in
            let rest = entries.filter {
                guard $0.source == folder else { return true }
                forgotten.insert($0.episode.id)
                moveCount -= 1
                return false
            }
            return rest.isEmpty ? nil : rest
        }
        arrivals = arrivals.filter {
            guard $0.value.destination == folder || $0.value.source == folder || forgotten.contains($0.key) else { return true }
            forgotten.formUnion([$0.key, $0.value.newID])
            return false
        }
        stopUnusedTimer()
        if !forgotten.isEmpty { didExpire?(forgotten) }
    }
    func stop() {
        pendingStop?.cancel(); pendingStop = nil
        expiry?.cancel(); expiry = nil; nextExpiry = nil
    }
}

extension PlayerStore {
    func independentLinkedRoots(_ first: UUID, _ second: UUID) -> Bool {
        if first == second { return true }
        guard let a = folders.first(where: { $0.id == first })?.directoryURL?.standardizedFileURL.path,
              let b = folders.first(where: { $0.id == second })?.directoryURL?.standardizedFileURL.path else { return false }
        let aPrefix = a.hasSuffix("/") ? a : a + "/"
        let bPrefix = b.hasSuffix("/") ? b : b + "/"
        return a != b && !a.hasPrefix(bPrefix) && !b.hasPrefix(aPrefix)
    }

    func indexLinkedRows(_ rows: [QueueItem], in queue: UUID) {
        indexedRoots.insert(queue)
        for row in rows {
            if let key = row.fileID { linkedByIdentity[key, default: []].insert(row.id) }
        }
    }

    // A destination can be observed first. Record only physically identical files from a
    // different path. Distinguish existing hard links on the utility executor, never on the UI thread.
    func watchLinkedArrivals(_ newRows: [QueueItem], in destination: UUID) {
        guard !newRows.isEmpty else { return }
        for folder in folders where folder.directoryURL != nil && !indexedRoots.contains(folder.id) {
            indexLinkedRows(queues[folder.id] ?? [], in: folder.id)
        }
        let counts = Dictionary(grouping: newRows, by: \.fileID)
        var checks: [(LinkedArrival, URL, String)] = []
        for row in newRows {
            guard let key = row.fileID, counts[key]?.count == 1, let ids = linkedByIdentity[key] else { continue }
            guard !ids.contains(where: { $0 != row.id && folderForItem[$0] == destination }) else { continue }
            let candidates = ids.compactMap { id -> QueueItem? in
                guard let folder = folderForItem[id], folder != destination,
                      let source = item(id), source.fileID == key, independentLinkedRoots(folder, destination) else { return nil }
                return source
            }
            guard candidates.count == 1, let source = candidates.first,
                  source.url.standardizedFileURL != row.url.standardizedFileURL else { continue }
            let receipt = LinkedArrival(source: folderForItem[source.id], sourceID: source.id, destination: destination, newID: row.id, date: Date())
            linkedMoves.note(receipt)
            checks.append((receipt, source.url, key))
        }
        guard !checks.isEmpty else { return }
        Task { [weak self] in
            let existing = await Self.existingLinkedSources(checks)
            guard let self, !shuttingDown else { return }
            var refresh = Set<UUID>()
            for (receipt, stillExists) in existing where linkedMoves.arrivals[receipt.sourceID]?.newID == receipt.newID {
                if stillExists { linkedMoves.removeReceipt(receipt.sourceID) }
                else if let source = folderForItem[receipt.sourceID] { refresh.insert(source) }
            }
            for source in refresh { monitors[source]?.refresh() }
        }
    }

    private nonisolated static func existingLinkedSources(_ checks: [(LinkedArrival, URL, String)]) async -> [(LinkedArrival, Bool)] {
        checks.compactMap { entry, url, key in
            var info = stat()
            if lstat(url.path, &info) == 0 {
                let object = ":\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
                return (entry, key.hasSuffix(object))
            }
            return errno == ENOENT || errno == ENOTDIR ? (entry, false) : nil
        }
    }

    func finishLinkedMove(_ move: LinkedMove, replacing placeholder: UUID, with row: QueueItem, in destination: UUID) {
        let isCurrent = currentID == row.id && hosted?.id == row.id
        if resumeItems[destination] == placeholder || (move.wasResume && (resumeItems[destination] == nil || isCurrent)) {
            resumeItems[destination] = row.id
            completedSeries[destination] = nil
        }
        if savedSelections[destination] == placeholder { remember(row.id, in: destination) }
        if let film = hosted, film.id == row.id {
            if film.prepared.url == move.episode.url { film.prepared.url = row.url }
            if film.source.media.url == move.episode.url { film.source.media.url = row.url }
            if isCurrent { row.position = confirmedPosition }
        }
        if let request = loadingRequest, request.id == row.id { begin(request) }
        linkedMoves.removeReceipt(row.id)
    }

    func matchEarlierDestination(for removed: QueueItem) {
        guard let receipt = linkedMoves.removeReceipt(removed.id), let i = index(receipt.newID),
              i.queue == receipt.destination else { return }
        let provisional = self[i]
        guard provisional.fileID == removed.fileID, let move = linkedMoves.take(provisional, in: i.queue, eligible: { self.independentLinkedRoots($0, i.queue) }) else { return }
        // The destination can be used before the source monitor reports the move.
        // Replacing its ID now would orphan the live session or erase newer progress.
        let id = provisional.id
        if currentID == id || loadingRequest?.id == id || pendingStart?.id == id || waitingStart?.id == id ||
            provisional.position > 0 || provisional.watched {
            return
        }
        let adopted = move.relocated(to: provisional)
        forgetLocation(of: provisional.id)
        self[i] = adopted
        indexLinkedRows([adopted], in: i.queue)
        trackRevisions[i.queue, default: 0] &+= 1
        folderForItem[adopted.id] = i.queue
        finishLinkedMove(move, replacing: provisional.id, with: adopted, in: i.queue)
        if displayedQueue == i.queue { queueDisplayRevision &+= 1 }
    }

    func cancelIfLinkedFileRemainsMissing(_ removed: Set<UUID>) {
        let relevant = [currentID, loadingRequest?.id, pendingStart?.id, waitingStart?.id].compactMap { $0 }
        let waiting = removed.intersection(relevant)
        cancelPlaybackForChangedItems(removed.subtracting(waiting))
        guard !waiting.isEmpty else { return }
        // Keep the open HTTP descriptor while the other folder delivers its rename event.
        // A second removal must also recheck the previous, still-missing session.
        let missing = waiting.union(relevant.filter { folderForItem[$0] == nil })
        linkedMoves.pendingStop?.cancel()
        linkedMoves.pendingStop = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, !shuttingDown else { return }
            cancelPlaybackForChangedItems(Set(missing.filter { self.folderForItem[$0] == nil }))
            linkedMoves.pendingStop = nil
        }
    }
}
