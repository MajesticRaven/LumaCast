import Foundation

extension PlayerStore {
    /// A bookmark can grant access even when its resolved URL has the same path.
    /// Return that URL to the reader, retaining independent queue and subtitle edits.
    func assetForReading(_ id: UUID) async -> QueueItem? {
        while !Task.isCancelled, !shuttingDown, let i = index(id) {
            let original = self[i]
            let resolveFile = original.needsBookmarkResolution
            let resolveSubtitle = original.externalSubtitle?.needsBookmarkResolution == true && original.externalSubtitle?.bookmark != nil
            guard resolveFile || resolveSubtitle else { return original }
            let entry = ManualFileMonitor.Entry(original)
            let subtitle = original.externalSubtitle
            let result = await Self.resolveAccess(entry, resolveFile: resolveFile, subtitle: subtitle)
            guard !Task.isCancelled, !shuttingDown, let current = index(id) else { return nil }
            var row = self[current]
            guard current.queue == i.queue, ManualFileMonitor.Entry(row) == entry,
                  row.needsBookmarkResolution == resolveFile,
                  row.externalSubtitle?.needsBookmarkResolution == subtitle?.needsBookmarkResolution,
                  row.externalSubtitle?.url == subtitle?.url, row.externalSubtitle?.bookmark == subtitle?.bookmark else { continue }
            // Store a granted URL once, including when its textual path is unchanged.
            // An unmounted volume stays eligible for a later attempt.
            guard result.fileResolved || result.subtitle?.needsBookmarkResolution != subtitle?.needsBookmarkResolution else { return row }
            if result.fileResolved { row.needsBookmarkResolution = false }
            row.url = result.url
            row.bookmark = result.bookmark
            row.externalSubtitle = result.subtitle
            self[current] = row
            if result.changed {
                if row.url != entry.url {
                    queueDisplayRevision &+= 1
                    updateManualFileMonitoring()
                }
                scheduleSave()
            }
            return row
        }
        return nil
    }

    private nonisolated static func resolveAccess(_ entry: ManualFileMonitor.Entry, resolveFile: Bool, subtitle: SubtitleAttachment?) async
        -> (url: URL, bookmark: Data?, subtitle: SubtitleAttachment?, fileResolved: Bool, changed: Bool) {
        var url = entry.url, bookmark = entry.bookmark
        var fileResolved = false, changed = false
        if resolveFile, let original = bookmark, let updated = FileAccess.resolvedBookmark(url: &url, bookmark: &bookmark) {
            if updated, FileAccess.isInTrash(url) || (entry.identity == nil && ManualFileMonitor.bookmarkBirthDiffers(original, at: url)) {
                url = entry.url
                bookmark = original
            } else {
                fileResolved = true
                changed = updated
            }
        }
        var attachment = subtitle
        if var value = attachment, value.needsBookmarkResolution,
           let updated = FileAccess.resolvedBookmark(url: &value.url, bookmark: &value.bookmark) {
            value.needsBookmarkResolution = false
            changed = changed || updated
            attachment = value
        }
        return (url, bookmark, attachment, fileResolved, changed)
    }

    func updateManualFileMonitoring() {
        guard canEditLibrary else { return }
        let manualQueues = [Self.rootQueue] + folders.compactMap { $0.directoryURL == nil ? $0.id : nil }
        let entries = manualQueues.flatMap { (queues[$0] ?? []).map(ManualFileMonitor.Entry.init) }
        guard !entries.isEmpty else {
            manualFileMonitor?.stop()
            manualFileMonitor = nil
            return
        }
        if manualFileMonitor == nil {
            manualFileMonitor = ManualFileMonitor { [weak self] changes in self?.applyManualFileChanges(changes) }
        }
        manualFileMonitor?.update(entries)
    }

    private struct ManualFileKey: Hashable {
        let path: String
        let identity: String

        init?(_ row: QueueItem) {
            guard let identity = row.fileID else { return nil }
            self.path = row.url.standardizedFileURL.path
            self.identity = identity
        }
    }

    private func coalesceManualRows(_ rows: [QueueItem], moved: Set<UUID> = [], added: Set<UUID> = [], resume: UUID?)
        -> (rows: [QueueItem], aliases: [UUID: UUID]) {
        var preferred: [ManualFileKey: Int] = [:]
        func priority(_ row: QueueItem) -> Int {
            if moved.contains(row.id) { return 4 }
            if row.id == currentID { return 3 }
            if row.position > 0 || row.watched { return 2 }
            return added.contains(row.id) ? 0 : 1
        }
        var duplicates = Set<Int>()
        for (index, row) in rows.enumerated() {
            guard let key = ManualFileKey(row) else { continue }
            if let previous = preferred[key] {
                let old = priority(rows[previous]), new = priority(row)
                if old > new || (old == new && row.id != resume) {
                    duplicates.insert(index)
                    continue
                }
                duplicates.insert(previous)
            }
            preferred[key] = index
        }
        guard !duplicates.isEmpty else { return (rows, [:]) }
        var aliases: [UUID: UUID] = [:]
        for index in duplicates {
            let row = rows[index]
            if let key = ManualFileKey(row), let winner = preferred[key] { aliases[row.id] = rows[winner].id }
        }
        return (rows.filter { aliases[$0.id] == nil }, aliases)
    }

    func coalesceRestoredManualRows() -> Bool {
        let manualQueues = [Self.rootQueue] + folders.compactMap { $0.directoryURL == nil ? $0.id : nil }
        var changed = false
        for queue in manualQueues {
            guard let rows = queues[queue] else { continue }
            let result = coalesceManualRows(rows, resume: resumeItems[queue])
            guard !result.aliases.isEmpty else { continue }
            let removed = Set(result.aliases.keys)
            queues[queue] = result.rows
            if let resume = resumeItems[queue], let winner = result.aliases[resume] { resumeItems[queue] = winner }
            let selected = queue == displayedQueue ? selection : savedSelections[queue]
            if let selected, let winner = result.aliases[selected] { remember(winner, in: queue) }
            forgetEpisodeHistory(removed, in: queue)
            for id in removed { forgetLocation(of: id) }
            changed = true
        }
        return changed
    }

    private func applyManualFileChanges(_ changes: [ManualFileMonitor.Update]) {
        guard !shuttingDown else { return }
        var accepted: [UUID: [UUID: ManualFileMonitor.Change]] = [:]
        for change in changes {
            guard let i = index(change.entry.id), ManualFileMonitor.Entry(self[i]) == change.entry else { continue }
            accepted[i.queue, default: [:]][change.entry.id] = change.change
        }
        var didChange = false
        var invalidated = Set<UUID>()
        func updateStamp(_ row: inout QueueItem, _ stamp: String) {
            defer { row.modificationStamp = stamp }
            guard let old = row.modificationStamp, old != stamp else { return }
            row.info = nil
            failedProbeIDs.remove(row.id)
            if SeriesReconciliation.contentChanged(old, stamp) {
                invalidated.insert(row.id)
                row.subtitleIndex = nil
                row.audioIndex = nil
            }
        }
        let retryGeneration = generation
        var retry: StartRequest?
        for (queue, updates) in accepted {
            guard let previous = queues[queue] else { continue }
            var removed = Set<UUID>(), missing = Set<UUID>(), moved = Set<UUID>()
            var replacements: [UUID: UUID] = [:]
            var modified = false
            let updated: [QueueItem] = previous.compactMap { item in
                guard let change = updates[item.id] else { return item }
                var row = item
                switch change {
                case .identified(let identity, let stamp):
                    if row.availability != .available { failedProbeIDs.remove(row.id) }
                    row.availability = .available
                    updateStamp(&row, stamp)
                    row.fileID = identity
                case .moved(let destination, let bookmark, let identity, let stamp):
                    moved.insert(row.id)
                    if let hosted, hosted.id == row.id {
                        if hosted.prepared.url == row.url { hosted.prepared.url = destination }
                        if hosted.source.media.url == row.url { hosted.source.media.url = destination }
                    }
                    if loadingRequest?.id == row.id { retry = loadingRequest }
                    row.availability = .available
                    updateStamp(&row, stamp)
                    row.url = destination
                    row.bookmark = bookmark
                    row.fileID = identity
                case .offline:
                    guard row.availability != .offline else { return row }
                    row.availability = .offline
                    row.info = nil
                case .missing:
                    guard row.availability != .missing else { return row }
                    row.availability = .missing
                    row.info = nil
                    modified = true
                    missing.insert(row.id)
                    // Keep a never-watched manual entry available for the existing Find File action.
                    guard row.watched || row.position > 0 || resumeItems[queue] == row.id ||
                            completedSeries[queue]?.itemID == row.id || currentID == row.id else { return row }
                    removed.insert(row.id)
                    modified = true
                    return nil
                case .replaced(let identity, let bookmark):
                    removed.insert(row.id)
                    let newID = UUID()
                    replacements[row.id] = newID
                    row = QueueItem(id: newID, url: row.url, info: nil, position: 0, bookmark: bookmark, fileID: identity)
                }
                modified = true
                return row
            }
            guard modified else { continue }
            didChange = true
            // A rename over another queued path can arrive together with the old
            // destination's replacement or in consecutive watcher notifications.
            let coalesced = moved.isEmpty && replacements.isEmpty ? (rows: updated, aliases: [:]) :
                coalesceManualRows(updated, moved: moved, added: Set(replacements.values), resume: resumeItems[queue])
            let rows = coalesced.rows
            let previousIDs = Set(previous.map(\.id))
            removed.formUnion(coalesced.aliases.keys.filter(previousIDs.contains))
            if let resume = resumeItems[queue], let winner = coalesced.aliases[replacements[resume] ?? resume] {
                resumeItems[queue] = winner
            }
            replaceRemovedResume(in: queue, previous: previous, removed: missing.union(removed))
            if !removed.isEmpty {
                cancelPlaybackForChangedItems(removed)
                forgetEpisodeHistory(removed, in: queue)
            }
            queues[queue] = rows
            trackRevisions[queue, default: 0] &+= 1
            for id in removed { forgetLocation(of: id) }
            for id in replacements.values where coalesced.aliases[id] == nil { folderForItem[id] = queue }
            if let selected = savedSelections[queue], removed.contains(selected),
               let oldIndex = previous.firstIndex(where: { $0.id == selected }) {
                let replacement = replacements[selected] ?? selected
                let next = coalesced.aliases[replacement] ?? replacements[selected] ??
                    (rows.isEmpty ? nil : rows[min(oldIndex, rows.count - 1)].id)
                remember(next, in: queue)
            }
            if displayedQueue == queue { queueDisplayRevision &+= 1 }
        }
        if didChange {
            handleRewrittenMedia(invalidated)
            updateManualFileMonitoring()
            updateMetadataRequests()
            scheduleSave()
            if let retry, generation == retryGeneration, loadingRequest?.id == retry.id { begin(retry) }
        }
    }
}
