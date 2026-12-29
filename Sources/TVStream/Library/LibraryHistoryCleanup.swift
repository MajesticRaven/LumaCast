import Foundation

extension LibraryState {
    mutating func removeFolders(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let removed = Set(items.filter { $0.folderID.map(ids.contains) == true }.map(\.id))
        folders?.removeAll { ids.contains($0.id) }
        for i in folders?.indices ?? 0..<0 {
            if let source = folders?[i].initialHistorySource, ids.contains(source) { folders?[i].initialHistorySource = nil }
        }
        items.removeAll { removed.contains($0.id) }
        if let selectedFolderID, ids.contains(selectedFolderID) { self.selectedFolderID = nil }
        if let selection, removed.contains(selection) { self.selection = nil }
        savedSelections = savedSelections?.filter { !ids.contains($0.key) && !removed.contains($0.value) }
        resumes = resumes?.filter { !ids.contains($0.key) && !removed.contains($0.value.itemID) }
        completedSeries = completedSeries?.filter { !ids.contains($0.key) && $0.value.itemID.map(removed.contains) != true }
        folderPlaybackSettings = folderPlaybackSettings?.filter { !ids.contains($0.key) }
        collapsedFolderIDs?.subtract(ids)
        recentLinkedMoves?.removeAll { ids.contains($0.source) || removed.contains($0.episode.id) }
        recentLinkedArrivals?.removeAll {
            ids.contains($0.destination) || $0.source.map(ids.contains) == true ||
                removed.contains($0.sourceID) || removed.contains($0.newID)
        }
    }

    // Keep an independently restorable backup of the rest of the library. A move
    // handoff replaces an obsolete row only for the remaining part of its real lifetime.
    mutating func redactHistory(_ ids: Set<UUID>, matching current: LibraryState) {
        let absent = ids.subtracting(current.items.map(\.id))
        if !absent.isEmpty {
            items.removeAll { absent.contains($0.id) }
            savedSelections = savedSelections?.filter { !absent.contains($0.value) }
            resumes = resumes?.filter { !absent.contains($0.value.itemID) }
            if let selected = selection, absent.contains(selected) { selection = nil }
            for (folder, marker) in completedSeries ?? [:] {
                guard let id = marker.itemID, absent.contains(id) else { continue }
                completedSeries?[folder] = current.completedSeries?[folder].map { SeriesCompletion(itemID: nil, relativePath: $0.relativePath) }
            }
        }
        let now = Date()
        var moves = (recentLinkedMoves ?? []).filter { !ids.contains($0.episode.id) && LinkedMoveHistory.isRecent($0.date, at: now) }
        moves += (current.recentLinkedMoves ?? []).filter { ids.contains($0.episode.id) && LinkedMoveHistory.isRecent($0.date, at: now) }
        recentLinkedMoves = moves.isEmpty ? nil : moves
        func affected(_ arrival: LinkedArrival) -> Bool { ids.contains(arrival.sourceID) || ids.contains(arrival.newID) }
        var arrivals = (recentLinkedArrivals ?? []).filter { !affected($0) && LinkedMoveHistory.isRecent($0.date, at: now) }
        arrivals += (current.recentLinkedArrivals ?? []).filter { affected($0) && LinkedMoveHistory.isRecent($0.date, at: now) }
        recentLinkedArrivals = arrivals.isEmpty ? nil : arrivals
    }
}
