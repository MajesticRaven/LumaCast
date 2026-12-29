import Foundation

@main
extension Audit {
    static func main() async {
        await run {
            try await common()
            try await moves()
            try await monitoredPlayback()
        }
    }

    private static func common() async throws {
        let store = PlayerStore(libraryURL: directory.appendingPathComponent("tracks.json"))
        defer { store.shutdown() }
        let queue = PlayerStore.rootQueue
        let movies = try (1...42).map { try file("Episode \($0).mkv") }
        store.add(movies)
        try await wait("track fixtures") { store.items.count == movies.count }
        let ids = store.items.map(\.id)
        let saved = FolderPlaybackSettings(subtitleTrack: FolderTrack(MediaTools.subtitleTrack))
        store.setFolderSettings(saved, in: queue)
        try require(await store.flushForQuit(), "Save initial track choice")
        let path = directory.appendingPathComponent("tracks.json")
        let prior = try Data(contentsOf: path)
        MediaTools.sourceHasSubtitles = true
        MediaTools.failedTrackFile = movies[1]
        var progress = [Int]()
        do {
            _ = try await store.commonTracks(in: queue, ids: ids) { progress.append($0) }
            throw Failure("Unreadable episode reported as empty intersection")
        } catch let failure as PlayerStore.TrackReadFailure {
            try require(failure.file == movies[1].lastPathComponent && failure.localizedDescription ==
                        L10n.text("Couldn’t read tracks from “\(movies[1].lastPathComponent)”."),
                        "Failure did not identify episode")
        }
        try require(progress == [1] && store.folderPlaybackSettings[queue] == saved && store.trackCache.isEmpty,
                    "Partial scan published stale options or dropped preference")
        try require(try Data(contentsOf: path) == prior, "Scan failure persisted a partial result")
        MediaTools.failedTrackFile = nil
        MediaTools.subtitleTracksByFile[movies[1].lastPathComponent] = []
        let empty = try await store.commonTracks(in: queue, ids: ids)
        try require(empty.isEmpty && store.folderPlaybackSettings[queue] == saved, "Successful empty result lost preference")
        var newer = saved
        newer.audioLanguage = "en"
        store.setFolderSettings(newer, in: queue)
        try require(await store.flushForQuit(), "Persist newer choice")
        let afterEdit = try await store.commonTracks(in: queue, ids: ids)
        let committed = try JSONDecoder().decode(LibraryState.self, from: Data(contentsOf: path))
        try require(afterEdit.isEmpty && store.folderPlaybackSettings[queue] == newer &&
                    committed.folderPlaybackSettings?[queue] == newer, "Retry overwrote newer choice")
        print("PASS LC-18 partial progress, named failure, retained selected track, successful empty retry")

        try Data([2]).write(to: movies[1], options: .atomic)
        MediaTools.subtitleTracksByFile.removeAll()
        store.manualFileMonitor?.stop()
        store.manualFileMonitor = nil
        progress = []
        let options = try await store.commonTracks(in: queue, ids: ids) { progress.append($0) }
        try require(progress.first == 1 && progress.last == ids.count && progress == progress.sorted() &&
                    options.subtitles.count == 1, "Missing scan progress or stale empty result")
        let reads = MediaTools.trackReads
        _ = try await store.commonTracks(in: queue, ids: ids)
        try require(MediaTools.trackReads == reads, "Repeat reread every track list")
        try Data([3]).write(to: movies[4], options: .atomic)
        _ = try await store.commonTracks(in: queue, ids: ids)
        try require(MediaTools.trackReads == reads + 1, "One change must reread one episode")
        store.trackCache.removeAll()
        let work = Task {
            try await store.commonTracks(in: queue, ids: ids) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do { _ = try await work.value; throw Failure("Cancelled scan published a result") }
        catch is CancellationError {}
        try require(store.trackCache.isEmpty && MediaTools.trackReads < reads + ids.count, "Cancelled scan committed")
        do {
            _ = try await store.commonTracks(in: queue, ids: ids) { _ in store.trackRevisions[queue, default: 0] += 1 }
            throw Failure("Changed folder accepted previous results")
        } catch is CancellationError {}
        try require(store.trackCache.isEmpty, "Stale task populated the cache")
        print("PASS LC-19 42 episodes, warm reads 0, replacement reads 1, in-flight cancellation and stale scan ignored")
    }

    private static func moves() async throws {
        let store = PlayerStore(libraryURL: directory.appendingPathComponent("moves.json"))
        defer { store.shutdown() }
        let root = try folder("root"), other = try folder("other"), nested = try folder("child", in: root)
        let src = SeriesFolder(id: UUID(), name: "source", directoryURL: root)
        let dst = SeriesFolder(id: UUID(), name: "destination", directoryURL: other)
        let child = SeriesFolder(id: UUID(), name: "nested", directoryURL: nested)
        store.folders = [src, dst, child]
        let video = try file("Movie.mkv", in: root)
        let copy = other.appendingPathComponent("Copy.mkv")
        try files.linkItem(at: video, to: copy)
        let imported = await QueueImporter.load([video, copy])
        try require(imported.rows.count == 2, "Expected two filesystem links")
        let old = imported.rows[0], new = imported.rows[1]
        old.position = 37
        try require(old.fileID != nil && old.fileID == new.fileID, "Hard-link fixture has no common identity")
        store.queues[src.id] = [old]
        store.folderForItem[old.id] = src.id
        store.queues[dst.id] = [new]
        store.folderForItem[new.id] = dst.id
        store.watchLinkedArrivals([new], in: child.id)
        try require(store.linkedMoves.arrivals.isEmpty, "Nested root received move")
        store.watchLinkedArrivals([new], in: dst.id)
        try require(store.linkedMoves.arrivals[old.id]?.newID == new.id, "Destination-first arrival lost")
        try await wait("hard link rejected") { store.linkedMoves.arrivals.isEmpty }
        try require(store.item(new.id)?.position == 0, "Hard link stole history")
        try files.removeItem(at: video)
        let duplicate = QueueItem(id: UUID(), url: other.appendingPathComponent("third.mkv"), info: nil,
                                  position: 0, bookmark: nil, fileID: new.fileID)
        store.watchLinkedArrivals([new, duplicate], in: dst.id)
        try require(store.linkedMoves.arrivals.isEmpty, "Ambiguous batch transferred history")
        store.watchLinkedArrivals([new], in: dst.id)
        store.linkedMoves.add(LinkedMove(source: src.id, row: old, wasResume: true))
        store.forgetLocation(of: old.id)
        store.queues[src.id] = []
        store.matchEarlierDestination(for: old)
        try require(store.item(new.id) == nil && store.item(old.id)?.position == 37 && store.item(old.id)?.url == copy &&
                    store.resumeItems[dst.id] == old.id, "Unique cross-root move failed to transfer identity, time and resume")
        store.forgetLocation(of: old.id)
        store.queues[dst.id] = []
        store.watchLinkedArrivals([duplicate], in: src.id)
        try require(store.linkedMoves.arrivals.isEmpty && store.linkedByIdentity[old.fileID!] == nil, "Stale identity remained")
        print("PASS LC-20 unique move preserved 37s, nested roots, hard links, ambiguous and deleted identities rejected")
    }
}

extension Audit {
    private static func monitoredPlayback() async throws {
        for linked in [false, true] {
            let root = try folder("active-\(linked)")
            let source = try folder("source", in: root)
            let destination = try folder("destination", in: root)
            let db = root.appendingPathComponent("store.json")
            let movie = try file("Before.mp4", in: source)
            let renamed = source.appendingPathComponent("After.mp4")
            let audio = MediaTrack(index: 1, language: "eng", title: "Audio", codec: "aac")
            MediaTools.audioByFilename = ["Before.mp4": [audio], "After.mp4": [audio]]
            MediaTools.sourceHasSubtitles = true
            let store = PlayerStore(libraryURL: db)
            defer { store.shutdown() }
            let target = linked ? store.linkFolder(at: destination) : nil
            let queue = linked ? store.linkFolder(at: source)! : PlayerStore.rootQueue
            if !linked { store.add([movie]) }
            try await wait("ready for metadata events") { store.selectedItem?.info != nil }
            guard let id = store.selection else { throw Failure("Active row missing") }
            store.selectAudio(1)
            store.selectSubtitleTrack(2, for: id)
            store.setSubtitlesEnabled(true, for: id)
            UPnP.commands.removeAll()
            UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
            store.selectDevice(UPnP.receiver)
            store.play(id)
            try await wait("live file playback") { store.phase == .playing }
            UPnP.actual.position = 27
            try await wait("live bookmark") { store.confirmedPosition == 27 }
            let commands = UPnP.commands
            func unchanged(_ reason: String) throws {
                try require(store.currentID == id && store.phase == .playing && store.hosted?.id == id &&
                            store.item(id)?.position == 27 && store.item(id)?.audioIndex == 1 &&
                            store.item(id)?.subtitleIndex == 2 && UPnP.commands == commands,
                            "Playback or choices changed on \(reason), linked=\(linked)")
            }
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: movie.path)
            store.refreshLinkedFolders()
            try await Task.sleep(for: .milliseconds(500))
            try unchanged("chmod")
            try files.moveItem(at: movie, to: renamed)
            store.refreshLinkedFolders()
            try await wait("metadata rename") { store.item(id)?.title == "After" }
            try unchanged("rename")
            let moved = destination.appendingPathComponent("After.mp4")
            if let target {
                try files.moveItem(at: renamed, to: moved)
                store.refreshLinkedFolders()
                try await wait("live cross-root move") { store.folderForItem[id] == target }
                try unchanged("move")
                try require(store.resumeItem(in: target)?.id == id, "Move lost resume")
            }
            let hard = source.appendingPathComponent("Copy.mp4")
            try files.linkItem(at: linked ? moved : renamed, to: hard)
            store.refreshLinkedFolders()
            if !linked {
                try await Task.sleep(for: .milliseconds(500))
                try unchanged("additional manual link")
                continue
            }
            try await wait("separate copy") {
                store.queues[queue]?.count == 1 && store.linkedMoves.arrivals[id] == nil
            }
            try unchanged("additional linked copy")
            guard let copy = store.queues[queue]?.first else { throw Failure("No linked copy") }
            try require(copy.id != id && copy.position == 0, "Hard link stole history")
            UPnP.actual = RendererStatus(state: "PLAYING", position: 5, duration: 100, uri: URL(string: "http://other/film"))
            store.play(copy.id)
            await store.commandTail?.value
            try require(store.currentID == id, "Foreign stream displaced original")
            try require(store.pendingStart?.id == copy.id, "Foreign stream missing pending copy")
            try require(store.loadingRequest == nil && store.confirmedPosition == 27 && UPnP.commands == commands,
                        "Pending copy mutated receiver or history")
            store.confirmTakeover(false)
            store.renameFolder(queue, to: "Later")
            for current in [store, nil] {
                let session = current ?? PlayerStore(libraryURL: db)
                session.refreshLinkedFolders()
                try await Task.sleep(for: .milliseconds(600))
                try require(session.queues[queue]?.map(\.id) == [copy.id] && session.queues[target!]?.map(\.id) == [id] &&
                            session.item(copy.id)?.position == 0 && session.item(id)?.position == 27 &&
                            session.resumeItem(in: target)?.id == id && session.folders.last?.name == "Later", "Replayed move changed history")
                try require(await session.flushForQuit(), "Save move replay")
                session.shutdown()
            }
        }
        print("Manual and linked choices survive chmod, rename and extra links. Live move, pending copy and replay after reopening.")
    }
}
