import Foundation

/// The row position is the single live clock. This snapshot stores an explicit
/// per-folder identity and absolute title time independently of browser selection.
struct FolderResume: Codable {
    let itemID: UUID
    let seconds: Double
}

extension FolderResume {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        itemID = try values.decode(UUID.self, forKey: .itemID)
        seconds = try values.decode(Double.self, forKey: .seconds)
        guard seconds.isFinite && seconds >= 0 else {
            throw DecodingError.dataCorruptedError(forKey: .seconds, in: values, debugDescription: "Invalid playback position")
        }
    }
}

// A completed season can receive a new episode after the last watched file was removed.
struct SeriesCompletion: Codable {
    var itemID: UUID?
    var relativePath: String?
}

extension PlayerStore {
    func setWatched(_ watched: Bool, for id: UUID) {
        guard canEditLibrary else { return }
        guard let i = index(id), self[i].watched != watched else { return }
        queueDisplayRevision &+= 1
        self[i].watched = watched
        if watched { manualFileMonitor?.refresh(id) }
        if watched, resumeItems[i.queue] == id {
            _ = advanceResume(after: i)
        } else if !watched, completedSeries[i.queue]?.itemID == id, resumeItems[i.queue] == nil {
            completedSeries[i.queue] = nil
            resumeItems[i.queue] = id
        }
        // A watched toggle is a user commit, like an observed end of playback.
        // Include any pending edits in the same immediately queued snapshot.
        saveJob?.cancel()
        persist()
    }

    @discardableResult
    func completeEpisode(_ id: UUID) -> QueueItem? {
        guard let i = index(id) else { return nil }
        self[i].position = 0
        if !self[i].watched {
            queueDisplayRevision &+= 1
            self[i].watched = true
        }
        return advanceResume(after: i)
    }

    private func advanceResume(after i: ItemIndex) -> QueueItem? {
        guard let rows = queues[i.queue] else { return nil }
        let ended = rows[i.row]
        let next = rows.dropFirst(i.row + 1).first { !$0.watched }
        resumeItems[i.queue] = next?.id
        completedSeries[i.queue] = next == nil
            ? SeriesCompletion(itemID: ended.id, relativePath: folders.first(where: { $0.id == i.queue })?.directoryURL == nil ? nil : relativeEpisodePath(ended, in: i.queue)) : nil
        if let next, savedSelections[i.queue] == ended.id { remember(next.id, in: i.queue) }
        return next
    }

    private func relativeEpisodePath(_ item: QueueItem, in queue: UUID) -> String {
        guard let root = folders.first(where: { $0.id == queue })?.directoryURL else { return item.url.lastPathComponent }
        let base = root.standardizedFileURL.path
        let prefix = base.hasSuffix("/") ? base : base + "/"
        let path = item.url.standardizedFileURL.path
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : item.url.lastPathComponent
    }

    func offerNextAfterCompletion(in queue: UUID, added: Set<UUID> = []) {
        guard resumeItems[queue] == nil, let marker = completedSeries[queue], let rows = queues[queue] else { return }
        let next: QueueItem?
        if let index = rows.firstIndex(where: { $0.id == marker.itemID }) {
            next = rows.dropFirst(index + 1).first { !$0.watched }
        } else if let order = marker.relativePath, folders.first(where: { $0.id == queue })?.directoryURL != nil {
            next = rows.first { !$0.watched && relativeEpisodePath($0, in: queue).localizedStandardCompare(order) == .orderedDescending }
        } else {
            next = rows.first { !$0.watched && added.contains($0.id) }
        }
        if let next {
            resumeItems[queue] = next.id
            if savedSelections[queue] == marker.itemID { remember(next.id, in: queue) }
            completedSeries[queue] = nil
        }
    }

    func resumeItem(in folderID: UUID?) -> QueueItem? {
        let queue = folderID ?? Self.rootQueue
        guard let id = resumeItems[queue], folderForItem[id] == queue else { return nil }
        return item(id)
    }

    func resumePlayback(in folderID: UUID?, episodeID: UUID? = nil) {
        guard canEditLibrary else { return }
        let queue = folderID ?? Self.rootQueue
        guard let id = episodeID ?? resumeItems[queue], folderForItem[id] == queue, let asset = item(id) else {
            message = L10n.text("Choose an episode to start watching.")
            return
        }
        guard !unavailableFolders.contains(queue) else {
            message = L10n.text("The folder is unavailable. Check that you can open it in Finder.")
            return
        }
        startPlayback(of: asset)
    }

    // Set this only after the TV has accepted playback (including a verified
    // resume seek). Picking a row, requesting takeover or preparing media cannot change it.
    func commitResume(for id: UUID) {
        guard let queue = folderForItem[id] else { return }
        completedSeries[queue] = nil
        if resumeItems[queue] == id { scheduleSave() }
        else {
            resumeItems[queue] = id
            persist()
        }
    }

    func forgetEpisodeHistory(_ ids: Set<UUID>, in queue: UUID) {
        guard !ids.isEmpty else { return }
        recentPreparation.discard(removedEpisodes: ids)
        if var completion = completedSeries[queue], let id = completion.itemID, ids.contains(id) {
            if folders.first(where: { $0.id == queue })?.directoryURL == nil { completion.relativePath = nil }
            else if let row = item(id) { completion.relativePath = relativeEpisodePath(row, in: queue) }
            completion.itemID = nil
            completedSeries[queue] = completion
        }
        persistence.forgetHistory(ids)
    }

    func replaceRemovedResume(in queue: UUID, previous: [QueueItem], removed: Set<UUID>,
                              linkedRows: [QueueItem]? = nil, relocation: SeriesReconciliation.Relocation? = nil) {
        guard let id = resumeItems[queue], removed.contains(id),
              let index = previous.firstIndex(where: { $0.id == id }) else { return }
        if let linkedRows {
            // An entire season may have changed while the app was closed. Include newly
            // discovered episodes in the same natural ordering as the directory listing.
            let old = previous[index]
            let path = relocation?.newPath(for: old.url) ?? old.url.path
            if let next = linkedRows.first(where: {
                let order = $0.url.path.localizedStandardCompare(path)
                return !$0.watched && (order == .orderedDescending || (order == .orderedSame && $0.url.path > path))
            }) {
                resumeItems[queue] = next.id
                return
            }
        }
        let next = previous[index...].first { !removed.contains($0.id) && !$0.watched }
            ?? previous[..<index].last { !removed.contains($0.id) && !$0.watched }
        resumeItems[queue] = next?.id
        if next == nil, linkedRows != nil {
            completedSeries[queue] = SeriesCompletion(itemID: nil, relativePath: relativeEpisodePath(previous[index], in: queue))
        }
    }

    func restoreResume(_ saved: [UUID: FolderResume]?, legacySelection: UUID?) {
        if let saved {
            for (queue, resume) in saved where folderForItem[resume.itemID] == queue &&
                resume.seconds.isFinite && resume.seconds >= 0 {
                resumeItems[queue] = resume.itemID
                item(resume.itemID)?.position = resume.seconds
            }
            return
        }
        // Old manifests stored no viewing dates. A partially watched selection
        // is the strongest local hint, followed by the last in-progress row in queue order.
        for (queue, rows) in queues {
            let oldSelection = savedSelections[queue] ?? (queue == displayedQueue ? legacySelection : nil)
            if let selected = item(oldSelection), folderForItem[selected.id] == queue, selected.position > 0 {
                resumeItems[queue] = selected.id
            } else if let latest = rows.last(where: { $0.position > 0 }) {
                resumeItems[queue] = latest.id
            }
        }
    }

    func resumeSnapshot() -> [UUID: FolderResume] {
        resumeItems.reduce(into: [:]) { result, entry in
            if folderForItem[entry.value] == entry.key, let asset = item(entry.value) {
                result[entry.key] = FolderResume(itemID: asset.id, seconds: asset.position)
            }
        }
    }
}
