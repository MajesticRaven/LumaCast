import SwiftUI

extension PlayerStore {
    private static let noVideoInImport = L10n.text("The selection contains no supported video files.")
    private static let discImageInImport = L10n.text("Open the ISO image in Finder and select a video file inside.")
    private static let unavailableLink = L10n.text("The folder is unavailable. Check its path and permissions.")
    private static let chooseVideoForRelink = L10n.text("Select a video file.")
    private static let duplicateRelink = L10n.text("This file is already in the selected folder.")

    private func clearImportError() {
        if message == Self.noVideoInImport || message == Self.discImageInImport { message = "" }
    }

    private func clearVideoSelectionError() {
        clearImportError()
        if message == Self.chooseVideoForRelink || message == Self.duplicateRelink { message = "" }
    }

    struct ItemIndex {
        let queue: UUID
        let row: Int
    }

    func item(_ id: UUID?) -> QueueItem? { index(id).map { self[$0] } }
    func index(_ id: UUID?) -> ItemIndex? {
        guard let id, let queue = folderForItem[id], let rows = queues[queue] else { return nil }
        // Repeated reads of the playing/visible episode are constant time. Verify
        // the hint after moves, insertions or directory reconciliation.
        if let row = lastKnownRow[id], rows.indices.contains(row), rows[row].id == id {
            return ItemIndex(queue: queue, row: row)
        }
        // A monitor batch or a folder track scan may visit every episode.
        // Repair the whole queue once on a miss, including after a reorder.
        for (row, item) in rows.enumerated() { lastKnownRow[item.id] = row }
        guard let row = lastKnownRow[id], rows.indices.contains(row), rows[row].id == id else { return nil }
        return ItemIndex(queue: queue, row: row)
    }

    func forgetLocation(of id: UUID) {
        if let folder = folderForItem[id], indexedRoots.contains(folder), let key = item(id)?.fileID {
            linkedByIdentity[key]?.remove(id)
            if linkedByIdentity[key]?.isEmpty == true { linkedByIdentity[key] = nil }
        }
        trackCache[id] = nil
        folderForItem.removeValue(forKey: id)
        lastKnownRow.removeValue(forKey: id)
    }

    subscript(_ index: ItemIndex) -> QueueItem {
        get { queues[index.queue]![index.row] }
        set { queues[index.queue]![index.row] = newValue }
    }

    func folderUnavailable(_ id: UUID) -> Bool { unavailableFolders.contains(id) }

    func selectFolder(_ id: UUID?) {
        guard canEditLibrary else { return }
        guard id != selectedFolderID, id == nil || folders.contains(where: { $0.id == id }) else { return }
        latestFinderOpen = nil
        finderLookup?.cancel()
        selectedFolderID = id
        cancelMetadataRequests()
        queueDisplayRevision &+= 1
        let remembered = savedSelections[displayedQueue]
        remember(items.first(where: { $0.id == remembered })?.id ?? items.first?.id, in: displayedQueue)
        if let selection { requestMetadata(for: selection) }
        scheduleSave()
    }

    func remember(_ id: UUID?, in queue: UUID) {
        savedSelections[queue] = id
        if queue == displayedQueue, selection != id { selection = id }
    }

    @discardableResult
    func createFolder(named name: String, parentID: UUID? = nil) -> UUID? {
        insertFolder(name: name, url: nil, parentID: parentID)
    }

    @discardableResult
    func linkFolder(at url: URL, parentID: UUID? = nil) -> UUID? {
        guard canEditLibrary else { return nil }
        guard url.isFileURL else { return nil }
        guard url.pathExtension.lowercased() != "movpkg" else {
            message = L10n.text("Select a folder containing video files. HLS packages are unsupported.")
            return nil
        }
        let access = FileAccess(url)
        defer { withExtendedLifetime(access) {} }
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              FileManager.default.isReadableFile(atPath: url.path) else {
            failedLinkURL = url
            message = Self.unavailableLink
            return nil
        }
        if failedLinkURL == url {
            failedLinkURL = nil
            if message == Self.unavailableLink { message = "" }
        }
        let directoryPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        if let existing = folders.first(where: {
            $0.directoryURL?.resolvingSymlinksInPath().standardizedFileURL.path == directoryPath
        }) {
            selectFolder(existing.id)
            monitors[existing.id]?.refresh()
            return existing.id
        }
        return insertFolder(name: url.lastPathComponent, url: url, parentID: parentID)
    }

    private func insertFolder(name: String, url: URL?, parentID: UUID?) -> UUID? {
        guard canEditLibrary else { return nil }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, parentID == nil || folders.contains(where: { $0.id == parentID }) else { return nil }
        let previousQueue = displayedQueue
        let folder = SeriesFolder(id: UUID(), name: title, parentID: parentID, directoryURL: url,
                                  bookmark: url.flatMap(FileAccess.makeBookmark), initialHistorySource: url == nil ? nil : previousQueue)
        folders.append(folder)
        selectFolder(folder.id)
        startMonitoring(folder)
        return folder.id
    }

    func renameFolder(_ id: UUID, to name: String) {
        guard canEditLibrary else { return }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let i = folders.firstIndex(where: { $0.id == id }) else { return }
        guard folders[i].name != title else { return }
        folders[i].name = title
        scheduleSave()
    }

    func deleteFolder(_ id: UUID) {
        guard canEditLibrary else { return }
        guard let folder = folders.first(where: { $0.id == id }) else { return }
        var removed: Set<UUID> = [id]
        var pending = [id]
        let children = Dictionary(grouping: folders, by: \.parentID)
        while let parent = pending.popLast() {
            for child in children[parent] ?? [] where removed.insert(child.id).inserted {
                pending.append(child.id)
            }
        }
        if let question = relocationQuestion, removed.contains(question.folderID) { cancelRelocation() }
        for job in imports.values where removed.contains(job.queue) { job.work.cancel() }
        let rows = Set(removed.flatMap { queues[$0]?.map(\.id) ?? [] })
        cancelPlaybackForChangedItems(rows)
        if let selectedFolderID, removed.contains(selectedFolderID) { selectFolder(folder.parentID) }
        for key in removed {
            forgetEpisodeHistory(Set((queues[key] ?? []).map(\.id)), in: key)
            monitors.removeValue(forKey: key)?.stop()
            if partialListings[key] != nil { partialListings[key] = nil }
            for row in queues[key] ?? [] { forgetLocation(of: row.id) }
            queues.removeValue(forKey: key)
            indexedRoots.remove(key)
            trackRevisions[key] = nil
            savedSelections.removeValue(forKey: key)
            resumeItems.removeValue(forKey: key)
            completedSeries.removeValue(forKey: key)
            linkedMoves.discard(folder: key)
            folderPlaybackSettings.removeValue(forKey: key)
        }
        collapsedFolderIDs.subtract(removed)
        unavailableFolders.subtract(removed)
        folders.removeAll { removed.contains($0.id) }
        for i in folders.indices {
            if let source = folders[i].initialHistorySource, removed.contains(source) { folders[i].initialHistorySource = nil }
        }
        persistence.forgetFolders(removed)
        updateManualFileMonitoring()
        scheduleSave()
    }

    func moveItem(_ id: UUID, toFolder destination: UUID?) {
        guard canEditLibrary else { return }
        guard let i = index(id), folders.first(where: { $0.id == i.queue })?.directoryURL == nil else { return }
        if let destination {
            guard let folder = folders.first(where: { $0.id == destination }), folder.directoryURL == nil else { return }
        }
        let key = destination ?? Self.rootQueue
        guard key != i.queue else { return }
        let asset = self[i]
        let path = asset.url.standardizedFileURL.path
        guard queues[key]?.contains(where: { $0.url.standardizedFileURL.path == path }) != true else {
            message = L10n.text("This episode is already in the selected folder.")
            return
        }
        let carriesResume = resumeItems[i.queue] == id
        cancelNextEpisode(affectedBy: [id])
        if carriesResume {
            replaceRemovedResume(in: i.queue, previous: queues[i.queue] ?? [], removed: [id])
            if resumeItems[key] == nil || (hosted?.id == id && currentID == id) {
                resumeItems[key] = id
                completedSeries[key] = nil
            }
        }
        queues[i.queue]?.remove(at: i.row)
        queues[key, default: []].append(asset)
        trackRevisions[key, default: 0] &+= 1
        trackRevisions[i.queue, default: 0] &+= 1
        folderForItem[id] = key
        if completedSeries[i.queue]?.itemID == id { completedSeries[i.queue]?.itemID = nil }
        offerNextAfterCompletion(in: key, added: [id])
        if savedSelections[i.queue] == id {
            let rows = queues[i.queue] ?? []
            remember(rows.isEmpty ? nil : rows[min(i.row, rows.count - 1)].id, in: i.queue)
        }
        if savedSelections[key] == nil || currentID == id { remember(id, in: key) }
        queueDisplayRevision &+= 1
        scheduleSave()
    }

    func resumeFinderOpen() {
        guard let pending = pendingFinderOpen else { return }
        pendingFinderOpen = nil
        openFilesFromFinder(pending.files, directories: pending.directories)
    }

    func openFilesFromFinder(_ urls: [URL], directories: [URL] = []) {
        guard !shuttingDown, !urls.isEmpty || !directories.isEmpty else { return }
        if restoring || persistence.recoveryPending {
            pendingFinderOpen = (urls, directories)
            return
        }
        guard canEditLibrary else { return }
        finderLookup?.cancel()
        latestFinderOpen = nil
        latestImportID = nil
        guard let first = urls.first else {
            for directory in directories { linkFolder(at: directory) }
            return
        }
        let request = UUID()
        let destination = selectedFolder?.directoryURL == nil ? displayedQueue : Self.rootQueue
        let singlePath = urls.count == 1 ? first.standardizedFileURL.path : nil
        let order = [displayedQueue] + ([Self.rootQueue] + folders.map(\.id)).filter { $0 != displayedQueue }
        latestFinderOpen = request

        func apply(_ index: FinderIndex, missing: [URL]) {
            let firstMatch = index.matches[first.standardizedFileURL.path]
            finderLookup = nil
            if let firstMatch {
                selectFolder(firstMatch.queue == Self.rootQueue ? nil : firstMatch.queue)
                remember(firstMatch.id, in: firstMatch.queue)
            } else {
                selectFolder(destination == Self.rootQueue ? nil : destination)
            }
            latestFinderOpen = firstMatch == nil ? request : nil
            if missing.isEmpty {
                importReport = nil
                clearImportError()
            } else {
                add(missing, in: destination, selectForFinder: firstMatch == nil ? request : nil)
            }
            // Linking selects the folder and supersedes pending lookups. Do it
            // only after the same event has started importing into its original queue.
            for directory in directories { linkFolder(at: directory) }
        }

        if folderForItem.count <= 256 && urls.count <= 256 {
            let index = FinderIndex(revision: queueRevision, order: order, queues: queues)
            apply(index, missing: index.missing(urls))
        } else {
            finderLookup = Task {
                while !Task.isCancelled, latestFinderOpen == request {
                    let revision = queueRevision
                    let cached = finderIndex.flatMap { index in
                        index.revision == revision && index.order == order &&
                            (index.complete || singlePath.flatMap { index.matches[$0] } != nil) ? index : nil
                    }
                    if let cached, urls.count <= 256 {
                        apply(cached, missing: cached.missing(urls))
                        return
                    }
                    let (index, missing) = await Task.detached { [queues] in
                        let index = cached ?? FinderIndex(revision: revision, order: order, queues: queues, stoppingAt: singlePath)
                        return (index, index.missing(urls))
                    }.value
                    guard !Task.isCancelled, latestFinderOpen == request, !shuttingDown else { return }
                    if revision != queueRevision { continue }
                    finderIndex = index
                    apply(index, missing: missing)
                    return
                }
            }
        }
    }

    // Keep at most one normalized snapshot. First match wins in visible-first
    // order, so a folder switch or any queue mutation invalidates that result.
    struct FinderIndex {
        let revision: Int
        let order: [UUID]
        private(set) var matches: [String: (queue: UUID, id: UUID)] = [:]
        private(set) var complete = false

        func missing(_ urls: [URL]) -> [URL] {
            urls.filter { matches[$0.standardizedFileURL.path] == nil }
        }

        init(revision: Int, order: [UUID], queues: [UUID: [QueueItem]], stoppingAt target: String? = nil) {
            self.revision = revision
            self.order = order
            for queue in order {
                for item in queues[queue] ?? [] {
                    let path = item.url.standardizedFileURL.path
                    if matches[path] == nil { matches[path] = (queue, item.id) }
                    // A first-row hit should never have to index the rest of the library.
                    if path == target { return }
                }
            }
            complete = true
        }
    }

    func add(_ urls: [URL], before insertionID: UUID? = nil, in destinationFolder: UUID? = nil,
             selectForFinder request: UUID? = nil) {
        let queue = destinationFolder ?? displayedQueue
        guard canEditLibrary, !urls.isEmpty, queue == Self.rootQueue ||
                folders.contains(where: { $0.id == queue && $0.directoryURL == nil }) else { return }
        let importID = UUID()
        // Linking a directory in this Finder event supersedes selection, but
        // only a newer import or open should supersede the file report.
        if request == nil || request == latestFinderOpen { latestImportID = importID }
        let previousSelection = selection
        let work = Task { [weak self] in
            let result = await QueueImporter.load(urls)
            guard let self else { return }
            defer {
                imports.removeValue(forKey: importID)
                if let request, request == latestFinderOpen { latestFinderOpen = nil }
            }
            guard !Task.isCancelled, !shuttingDown,
                  queue == Self.rootQueue || folders.contains(where: { $0.id == queue }) else { return }
            var revision: Int
            var prepared: (rows: [QueueItem], report: QueueImporter.Report)
            repeat {
                revision = queueRevision
                prepared = await Task.detached { [rows = queues[queue] ?? []] in
                    result.excluding(rows)
                }.value
                guard !Task.isCancelled, !shuttingDown else { return }
            } while revision != queueRevision
            let (fresh, report) = prepared
            let currentRequest = request == nil || request == latestFinderOpen
            let ownsReport = latestImportID == importID
            let visibleRequest = currentRequest && queue == displayedQueue
            defer {
                if ownsReport {
                    importReport = report.hasIssues ? report : nil
                    latestImportID = nil
                }
            }
            guard let first = result.rows.first else {
                if visibleRequest && ownsReport {
                    message = urls.count == 1 && urls[0].pathExtension.lowercased() == "iso" ? Self.discImageInImport : Self.noVideoInImport
                    if request != nil, selection == nil, let available = items.first { remember(available.id, in: queue) }
                }
                return
            }
            if ownsReport {
                if visibleRequest { clearVideoSelectionError() }
                else { clearImportError() }
            }
            let shouldSelect = request != nil && visibleRequest && selection == previousSelection
            // An overlapping import may already have inserted the first file Finder asked to reveal.
            let firstID = shouldSelect && fresh.first?.id != first.id
                ? items.first(where: { $0.url.standardizedFileURL == first.url.standardizedFileURL })?.id : first.id
            guard !fresh.isEmpty else {
                if shouldSelect, let firstID { remember(firstID, in: queue) }
                return
            }
            let destination = insertionID.flatMap { anchor in self.queues[queue]?.firstIndex(where: { $0.id == anchor }) }
                ?? queues[queue, default: []].count
            queues[queue, default: []].insert(contentsOf: fresh, at: destination)
            for asset in fresh { folderForItem[asset.id] = queue }
            trackRevisions[queue, default: 0] &+= 1
            updateManualFileMonitoring()
            if queue == displayedQueue { queueDisplayRevision &+= 1 }
            if shouldSelect, let firstID { remember(firstID, in: queue) }
            else if currentRequest || latestFinderOpen == nil, savedSelections[queue] == nil { remember(fresh.first?.id, in: queue) }
            offerNextAfterCompletion(in: queue, added: Set(fresh.map(\.id)))
            scheduleSave()
        }
        imports[importID] = (queue, work)
    }

    func setMetadataViewport(_ ids: [UUID], in folder: UUID?) {
        guard !shuttingDown, folder == selectedFolderID, visibleProbeIDs != ids else { return }
        visibleProbeIDs = ids
        settlingViewport?.cancel()
        settlingViewport = nil
        if ids.contains(where: { id in
            guard id != selection, !failedProbeIDs.contains(id), let row = item(id) else { return false }
            return row.info == nil && row.listDuration == nil
        }) {
            // Avoid starting a new ffprobe process on every page of a trackpad fling.
            // The selected episode bypasses this delay, including after a click mid-scroll.
            settlingViewport = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled, let self else { return }
                settlingViewport = nil
                updateMetadataRequests()
            }
        }
        updateMetadataRequests()
    }

    func requestMetadata(for id: UUID) {
        guard id == selection || visibleProbeIDs.contains(id) else { return }
        failedProbeIDs.remove(id)
        if selectedProbeError?.id == id { selectedProbeError = nil }
        if item(id)?.availability != .available { manualFileMonitor?.refresh(id) }
        updateMetadataRequests()
    }

    func updateMetadataRequests() {
        guard canEditLibrary else { return }
        if unavailableFolders.contains(displayedQueue) {
            if probes != nil { cancelProbeWorker() }
            return
        }
        var candidates = visibleProbeIDs
        if let selection {
            candidates.removeAll { $0 == selection }
            candidates.insert(selection, at: 0)
        }
        failedProbeIDs.formIntersection(candidates)
        candidates.removeAll { id in
            guard !failedProbeIDs.contains(id), folderForItem[id] == displayedQueue, let row = item(id) else { return true }
            return row.availability != .available || row.info != nil || (id != selection && (phase.defersListDurations || row.listDuration != nil))
        }
        if let activeProbe, !candidates.contains(activeProbe) || activeProbeReadsDetails != (activeProbe == selection)
            || (selection == candidates.first && activeProbe != selection) {
            cancelProbeWorker()
        }
        pendingProbes = candidates.filter { $0 != activeProbe && (settlingViewport == nil || $0 == selection) }[...]
        guard probes == nil, !pendingProbes.isEmpty else { return }
        let generation = probeGeneration
        probes = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled, let id = pendingProbes.popFirst() {
                activeProbe = id
                let readsDetails = id == selection
                activeProbeReadsDetails = readsDetails
                guard let asset = await assetForReading(id), asset.info == nil else {
                    if generation == probeGeneration { activeProbe = nil }
                    continue
                }
                let access = FileAccess(asset.url)
                let result: QueueMetadata
                do {
                    if readsDetails { result = .details(try await MediaTools.probe(asset.url)) }
                    else { result = .duration(try await MediaTools.listDuration(asset.url)) }
                } catch { result = .failed(error) }
                withExtendedLifetime(access) {}
                guard !Task.isCancelled, generation == probeGeneration else { return }
                activeProbe = nil
                guard let i = index(id), i.queue == displayedQueue else { continue }
                if self[i].availability != .available || self[i].url != asset.url || self[i].modificationStamp != asset.modificationStamp {
                    updateMetadataRequests()
                } else {
                    guard self[i].info == nil else { continue }
                    switch result {
                    case .details(let info):
                        selectedProbeError = nil
                        self[i].info = info
                    case .duration(let seconds): self[i].listDuration = seconds
                    case .failed(let error):
                        if readsDetails && selection == id {
                            let reason = (error as? LocalizedError)?.errorDescription ?? L10n.text("Couldn’t read this video. Check the file and its permissions.")
                            RuntimeLog.shared.record("media.inspect", code: (error as NSError).code)
                            selectedProbeError = (id, reason)
                        }
                        failedProbeIDs.insert(id)
                        continue
                    }
                    queueMetadataRevision &+= 1
                }
            }
            if generation == probeGeneration { probes = nil }
        }
    }

    private enum QueueMetadata {
        case details(MediaInfo)
        case duration(Double)
        case failed(Error)
    }

    private func cancelProbeWorker() {
        probeGeneration &+= 1
        probes?.cancel()
        probes = nil
        pendingProbes = []
        activeProbe = nil
    }

    func cancelMetadataRequests() {
        settlingViewport?.cancel()
        settlingViewport = nil
        cancelProbeWorker()
        visibleProbeIDs.removeAll()
        failedProbeIDs.removeAll()
    }

    func relink(_ id: UUID, to url: URL, in destination: UUID? = nil) {
        guard canEditLibrary else { return }
        let queue = destination ?? displayedQueue
        guard let i = index(id), url.isFileURL, i.queue == queue,
              folders.first(where: { $0.id == queue })?.directoryURL == nil else { return }
        let access = FileAccess(url)
        defer { withExtendedLifetime(access) {} }
        guard QueueImporter.acceptsFile(url) else { message = Self.chooseVideoForRelink; return }
        let path = url.standardizedFileURL.path
        guard queues[queue]?.contains(where: { $0.id != id && $0.url.standardizedFileURL.path == path }) != true else {
            message = Self.duplicateRelink
            return
        }
        clearVideoSelectionError()
        var row = self[i]
        let identity = ManualFileMonitor.identity(at: url)
        if let identity, row.fileID == identity, row.url.resolvingSymlinksInPath().standardizedFileURL ==
            url.resolvingSymlinksInPath().standardizedFileURL {
            row.availability = .available
            self[i] = row
            requestMetadata(for: id)
            if let bookmark = FileAccess.makeBookmark(url) {
                row.bookmark = bookmark
                self[i] = row
                updateManualFileMonitoring()
                scheduleSave()
            }
            return
        }
        cancelPlaybackForChangedItems([id])
        trackRevisions[queue, default: 0] &+= 1
        row.availability = .available
        row.url = url
        row.bookmark = FileAccess.makeBookmark(url)
        row.needsBookmarkResolution = false
        if identity == nil || identity != row.fileID { row.subtitleIndex = nil }
        row.fileID = identity
        row.modificationStamp = nil
        row.info = nil
        row.audioIndex = nil
        row.explicitAutomaticAudio = false
        row.externalSubtitle = nil
        row.wantsRemux = false
        self[i] = row
        updateManualFileMonitoring()
        queueDisplayRevision &+= 1
        requestMetadata(for: id)
        scheduleSave()
    }

    func remove(_ ids: Set<UUID>) {
        guard canEditLibrary else { return }
        guard selectedFolder?.directoryURL == nil else { return }
        let removed = ids.filter { folderForItem[$0] == displayedQueue }
        guard !removed.isEmpty else { return }
        let replacement: UUID?
        if let selected = selection, removed.contains(selected), let row = index(selected)?.row {
            replacement = items[row...].first { !removed.contains($0.id) }?.id
                ?? items[..<row].last { !removed.contains($0.id) }?.id
        } else { replacement = selection }
        replaceRemovedResume(in: displayedQueue, previous: items, removed: removed)
        forgetEpisodeHistory(removed, in: displayedQueue)
        cancelPlaybackForChangedItems(removed)
        trackRevisions[displayedQueue, default: 0] &+= 1
        queues[displayedQueue]?.removeAll { removed.contains($0.id) }
        for id in removed { forgetLocation(of: id) }
        updateManualFileMonitoring()
        queueDisplayRevision &+= 1
        if selection != replacement { remember(replacement, in: displayedQueue) }
        scheduleSave()
    }

    func handleRewrittenMedia(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        failedProbeIDs.subtract(ids)
        // File events can arrive after Play has already published the updated bytes.
        // Retire only an obsolete session and preserve the user's latest request.
        if let film = hosted, ids.contains(film.id), let row = item(film.id) {
            Task {
                let revision = try? await Self.readRevision(row.url)
                guard !shuttingDown, hosted === film, item(row.id)?.url == row.url,
                      revision == nil || revision != film.source.sourceRevision else { return }
                let request = loadingRequest ?? pendingStart ?? waitingStart
                endSession(clearID: true)
                if let request { begin(request) }
            }
        }
        if let request = loadingRequest, ids.contains(request.id), hosted?.id != request.id {
            begin(request)
        }
    }

    func cancelPlaybackForChangedItems(_ ids: Set<UUID>) {
        cancelNextEpisode(affectedBy: ids)
        failedProbeIDs.subtract(ids)
        for id in subtitleChecks.keys.filter(ids.contains) { subtitleChecks.removeValue(forKey: id)?.cancel() }
        if let error = subtitleSelectionError, ids.contains(error.episode) { subtitleSelectionError = nil }
        if let waitingStart, ids.contains(waitingStart.id) { self.waitingStart = nil }
        if let currentID, ids.contains(currentID) {
            let pending = loadingRequest ?? pendingStart
            endSession(clearID: true)
            message = ""
            if let pending, !ids.contains(pending.id), pending.nextEpisode == nil { begin(pending) }
        } else if let requestedID = loadingRequest?.id ?? pendingStart?.id, ids.contains(requestedID) {
            cancelPendingPlayback()
        }
    }

    func move(from source: IndexSet, to offset: Int) {
        guard canEditLibrary else { return }
        guard selectedFolder?.directoryURL == nil, source.allSatisfy(items.indices.contains), (0...items.count).contains(offset) else { return }
        queues[displayedQueue]?.move(fromOffsets: source, toOffset: offset)
        queueDisplayRevision &+= 1
        scheduleSave()
    }
}
