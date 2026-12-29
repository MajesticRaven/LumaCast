import Foundation

extension PlayerStore {
    struct PartialListing: Equatable {
        let videoCount: Int
        let unreadable: [String]

        init?(snapshot: SeriesDirectorySnapshot?) {
            guard let snapshot, !snapshot.unreadableSubtrees.isEmpty else { return nil }
            // Only count this scan's readable entries. The queue may also
            // contain older rows retained while a subtree is inaccessible.
            videoCount = snapshot.files.count
            unreadable = snapshot.unreadableRelativePaths
        }

        func text(for folder: String) -> String {
            let count = L10n.text("\(videoCount) videos")
            let paths = unreadable.joined(separator: ", ")
            return "\(folder) · \(count)\n\(L10n.text("Unreadable")) (\(unreadable.count)) · \(paths)"
        }
    }

    func refreshLinkedFolder(_ id: UUID) {
        monitors[id]?.refresh()
        if id == displayedQueue, !failedProbeIDs.isEmpty {
            failedProbeIDs.removeAll()
            updateMetadataRequests()
        }
    }

    func refreshLinkedFolders(afterActivation: Bool = false) {
        guard canEditLibrary else { return }
        manualFileMonitor?.refresh(afterActivation: afterActivation)
        for monitor in monitors.values { monitor.refresh(afterActivation: afterActivation) }
    }

    func locateLinkedFolder(_ id: UUID, at url: URL) {
        guard canEditLibrary else { return }
        guard url.isFileURL, let folder = folders.first(where: { $0.id == id }), folder.directoryURL != nil else { return }
        guard !FileAccess.isInTrash(url) else {
            message = L10n.text("Restore the folder from the Trash first.")
            return
        }
        let access = FileAccess(url)
        defer { withExtendedLifetime(access) {} }
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            message = L10n.text("Couldn’t open the folder. Check its path and permissions.")
            return
        }
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard !folders.contains(where: { $0.id != id && $0.directoryURL?.resolvingSymlinksInPath().standardizedFileURL.path == path }) else {
            message = L10n.text("This folder is already linked to another library entry.")
            return
        }
        inspectRelocation(folder, to: url)
    }

    func startMonitoring(_ folder: SeriesFolder, at destination: URL? = nil) {
        guard canEditLibrary else { return }
        guard let oldRoot = folder.directoryURL else { return }
        let url = destination ?? oldRoot
        let bookmark = destination == nil ? folder.bookmark : FileAccess.makeBookmark(url) ?? folder.bookmark
        var relocation = destination.map { SeriesReconciliation.Relocation(from: oldRoot, to: $0, userSelected: false) }
        var initialQueue = folder.initialHistorySource
        var confirmedListing = false
        monitors[folder.id]?.stop()
        var legacyEpisodes: (@Sendable () -> LinkedRootIdentity.LegacyEpisodes?)?
        if folder.rootIdentity == nil, destination == nil, let bookmark, let previous = queues[folder.id], !previous.isEmpty {
            let fileIDs = previous.map(\.fileID)
            legacyEpisodes = { LinkedRootIdentity.LegacyEpisodes(bookmark: bookmark, fileIDs: fileIDs) }
        }
        monitors[folder.id] = SeriesDirectoryMonitor(url: url, knownRoot: folder.rootIdentity, legacyEpisodes: legacyEpisodes, movedRoot: {
            var resolved = url, data = bookmark
            guard FileAccess.resolveBookmark(url: &resolved, bookmark: &data),
                  resolved.standardizedFileURL.resolvingSymlinksInPath().path != url.standardizedFileURL.resolvingSymlinksInPath().path,
                  (try? resolved.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
            return resolved
        }, onMove: { [weak self] moved in
            guard let self, let latest = folders.first(where: { $0.id == folder.id }) else { return }
            startMonitoring(latest, at: moved)
        }) { [weak self] snapshot in
            guard let self, !shuttingDown, let index = folders.firstIndex(where: { $0.id == folder.id }) else { return }
            let partial = PartialListing(snapshot: snapshot)
            if partialListings[folder.id] != partial { partialListings[folder.id] = partial }
            guard let snapshot else {
                if !unavailableFolders.contains(folder.id) { unavailableFolders.insert(folder.id) }
                return
            }
            let complete = snapshot.unreadableSubtrees.isEmpty
            // An automatically located root can publish after a complete scan;
            // a partial scan cannot establish which previous rows moved or vanished.
            if !complete, relocation != nil {
                unavailableFolders.insert(folder.id)
                return
            }
            if folders[index].rootIdentity != snapshot.rootIdentity {
                folders[index].rootIdentity = snapshot.rootIdentity
                scheduleSave()
            }
            if snapshot.removedRoot {
                forgetRemovedLinkedRoot(folder.id)
            } else {
                reconcile(snapshot, in: folder.id, seedFrom: initialQueue, relocation: relocation)
            }
            if complete, initialQueue != nil {
                initialQueue = nil
                folders[index].initialHistorySource = nil
                scheduleSave()
            }
            if complete, !confirmedListing {
                confirmedListing = true
                persistence.confirmLinkedListing(in: folder.id, rows: queues[folder.id] ?? []) { [weak self] in self?.scheduleSave() }
            }
            guard !snapshot.removedRoot else { return }
            if relocation != nil {
                if folders[index].name == oldRoot.lastPathComponent { folders[index].name = url.lastPathComponent }
                folders[index].directoryURL = url
                folders[index].bookmark = bookmark
                scheduleSave()
                relocation = nil
            }
            if unavailableFolders.contains(folder.id) { unavailableFolders.remove(folder.id) }
        }
    }

    private func forgetRemovedLinkedRoot(_ queue: UUID) {
        let ids = Set((queues[queue] ?? []).map(\.id))
        forgetEpisodeHistory(ids, in: queue)
        linkedMoves.discard(folder: queue)
        unavailableFolders.insert(queue)
        cancelPlaybackForChangedItems(ids)
        for id in ids { forgetLocation(of: id) }
        queues[queue] = []
        trackRevisions[queue, default: 0] &+= 1
        resumeItems[queue] = nil
        completedSeries[queue] = nil
        remember(nil, in: queue)
        if queue == displayedQueue { queueDisplayRevision &+= 1 }
        scheduleSave()
    }

    func reconcile(_ snapshot: SeriesDirectorySnapshot, in queue: UUID, seedFrom: UUID?, relocation: SeriesReconciliation.Relocation?) {
        let previous = queues[queue] ?? []
        var seeds: [String: QueueItem] = [:]
        var preferredSeed: UUID?
        var resumeSeeds: [UUID: Int] = [:]
        if let seedFrom {
            let manualQueues = [Self.rootQueue] + folders.compactMap { $0.directoryURL == nil ? $0.id : nil }
            let searchOrder = manualQueues.contains(seedFrom) ? [seedFrom] + manualQueues.filter { $0 != seedFrom } : manualQueues
            for (priority, key) in searchOrder.enumerated() {
                if let anchor = resumeItems[key] { resumeSeeds[anchor] = priority }
                for row in queues[key] ?? [] {
                    let path = row.url.standardizedFileURL.path
                    if seeds[path] == nil { seeds[path] = row }
                }
            }
            preferredSeed = searchOrder.compactMap { savedSelections[$0] }.first
        }
        guard let change = SeriesReconciliation(previous: previous, snapshot: snapshot, seeds: seeds, preferredSeed: preferredSeed,
                                                resumeSeeds: resumeSeeds, relocation: relocation) else { return }
        let checkTransfers = relocation == nil && folders.lazy.filter { $0.directoryURL != nil }.prefix(2).count == 2
        var rows = change.rows
        var movedHere: [(LinkedMove, UUID, QueueItem)] = []
        var arrivals: [QueueItem] = []
        let outgoing = checkTransfers ? previous.filter { change.removed.contains($0.id) && $0.fileID != nil } : []
        if checkTransfers {
            linkedMoves.prune()
            for row in outgoing {
                linkedMoves.add(LinkedMove(source: queue, row: row, wasResume: resumeItems[queue] == row.id))
            }
            let incoming = rows.filter { change.inserted.contains($0.id) }
            let counts = Dictionary(grouping: incoming, by: \.fileID)
            for i in rows.indices where change.inserted.contains(rows[i].id) {
                let discovered = rows[i]
                guard counts[discovered.fileID]?.count == 1 else { continue }
                if let transfer = linkedMoves.take(discovered, in: queue, eligible: { independentLinkedRoots($0, queue) }) {
                    rows[i] = transfer.relocated(to: discovered)
                    movedHere.append((transfer, discovered.id, rows[i]))
                } else { arrivals.append(discovered) }
            }
        }
        if let hosted, let moved = change.renames[hosted.id] {
            if hosted.prepared.url == moved.old { hosted.prepared.url = moved.new }
            if hosted.source.media.url == moved.old { hosted.source.media.url = moved.new }
        }
        let retryGeneration = generation
        let retry = loadingRequest.flatMap { change.renames[$0.id] != nil ? $0 : nil }
        forgetEpisodeHistory(change.removed, in: queue)
        replaceRemovedResume(in: queue, previous: previous, removed: change.removed, linkedRows: rows, relocation: relocation)
        if checkTransfers { cancelIfLinkedFileRemainsMissing(change.removed) }
        else { cancelPlaybackForChangedItems(change.removed) }
        for id in change.removed { forgetLocation(of: id) }
        for row in rows { folderForItem[row.id] = queue }
        queues[queue] = rows
        indexLinkedRows(rows, in: queue)
        trackRevisions[queue, default: 0] &+= 1
        failedProbeIDs.subtract(change.needsProbe)
        handleRewrittenMedia(change.invalidated)
        if !movedHere.isEmpty { persistence.forgetHistory(Set(movedHere.map { $0.0.episode.id })) }
        for (transfer, provisional, row) in movedHere {
            finishLinkedMove(transfer, replacing: provisional, with: row, in: queue)
        }
        for row in outgoing { matchEarlierDestination(for: row) }
        if checkTransfers { watchLinkedArrivals(arrivals, in: queue) }
        if resumeItems[queue] == nil, completedSeries[queue] == nil, let seeded = change.seededResume,
           folderForItem[seeded] == queue {
            resumeItems[queue] = seeded
        }
        offerNextAfterCompletion(in: queue, added: change.inserted)
        if !rows.contains(where: { $0.id == savedSelections[queue] }) {
            let oldIndex = previous.firstIndex { $0.id == savedSelections[queue] } ?? 0
            remember(change.seededSelection ?? (rows.isEmpty ? nil : rows[min(oldIndex, rows.count - 1)].id), in: queue)
        }
        if queue == displayedQueue {
            queueDisplayRevision &+= 1
            failedProbeIDs.subtract(change.renames.keys)
            updateMetadataRequests()
        }
        scheduleSave()
        if let retry, generation == retryGeneration, loadingRequest?.id == retry.id { begin(retry) }
    }
}
