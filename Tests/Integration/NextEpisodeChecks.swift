import Foundation

extension SessionChecks {
    static func checkAutoplayAtFractionalEnd(in root: URL) async throws {
        let store = PlayerStore(libraryURL: root.appendingPathComponent("fractional-eof.json"))
        defer { store.shutdown() }
        let files = (122...126).map { root.appendingPathComponent("Fractional EOF \($0).avi") }
        for file in files { try Data([1]).write(to: file) }
        store.add(files)
        try await until("import the autoplay episodes") { store.items.count == files.count }
        let ids = store.items.map(\.id)
        store.device = UPnP.receiver
        store.preferences.nextEpisode = .immediately
        store.preferences.watchedRule = .atEnd
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        store.play(ids[0])
        try await until("start episode 122") { store.currentID == ids[0] && store.phase == .playing }

        let length = 1_414.320
        for i in [0, 1, 2] {
            guard let film = store.hosted else { throw CheckError.failure("missing episode for autoplay") }
            film.source.duration = length
            film.prepared.mediaInfo.duration = 1_414.360
            UPnP.actual.duration = length.rounded(.down)
            UPnP.actual.position = 1_413.310
            try await until("confirm the final reported playhead") { store.confirmedPosition == 1_413.310 }
            // Some Samsung reports keep the last clock, others clear it or
            // briefly leave the transport error set at the end of the old URI.
            if i == 1 {
                UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
            } else {
                UPnP.actual.state = "STOPPED"
                UPnP.actual.playbackError = i == 2
            }
            try await until("autoplay after the receiver's fractional EOF", seconds: 6) {
                store.currentID == ids[i + 1] && store.phase == .playing
            }
            try expect(store.item(ids[i])?.watched == true && store.item(ids[i])?.position == 0,
                       "the prior episode must be watched and lose its near-end bookmark")
        }

        guard let lastPlayed = store.hosted else { throw CheckError.failure("missing final fixture stream") }
        lastPlayed.source.duration = length
        lastPlayed.prepared.mediaInfo.duration = 1_414.360
        UPnP.actual.duration = length
        UPnP.actual.position = 1_411.310
        try await until("sample a manual stop well before EOF") { store.confirmedPosition == 1_411.310 }
        UPnP.actual.state = "STOPPED"
        try await until("stop before the end stays paused", seconds: 6) { store.phase == .paused }
        try expect(store.currentID == ids[3] && store.item(ids[3])?.watched == false && store.item(ids[3])?.position == 1_411.310,
                   "stopping before the final clock window must keep the bookmark")
        print("PASS autoplay at fractional EOF with retained or reset clocks, stale error, and earlier manual stop")
    }

    static func checkNextEpisodeSettings(in root: URL) async throws {
        try await checkStopDuringAutoplayFallback(in: root, delayedRejection: false)
        try await checkStopDuringAutoplayFallback(in: root, delayedRejection: true)
        let store = PlayerStore(libraryURL: root.appendingPathComponent("next-episode.json"))
        defer {
            store.shutdown()
            FileServer.statusAfterPublication = nil
        }
        let urls = ["First.mp4", "Second.mp4", "Third.mp4", "Elsewhere.mp4"].map { root.appendingPathComponent($0) }
        for url in urls { try Data([0]).write(to: url) }
        let folder = store.createFolder(named: "Season")!
        store.add(Array(urls.prefix(3)))
        try await until("season imported") { store.items.count == 3 }
        let ids = store.items.map(\.id)
        store.setWatched(true, for: ids[1])
        let other = store.createFolder(named: "Another season")!
        store.add([urls[3]])
        try await until("another season imported") { store.items.count == 1 }
        let elsewhere = store.items[0].id
        store.preferences.nextEpisode = .stop
        store.setFolderSettings(.init(nextEpisode: .afterCountdown), in: folder)
        store.device = UPnP.receiver
        let idleTV = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)

        func finishFirst() async throws {
            UPnP.actual = idleTV
            store.play(ids[0])
            try await until("first episode started") { store.currentID == ids[0] && store.phase == .playing }
            UPnP.actual.state = "STOPPED"
            UPnP.actual.position = 100
            try await until("folder countdown appears at EOF") { store.nextEpisodeCountdown?.nextID == ids[2] }
            try expect(store.nextEpisodeCountdown?.queue == folder && store.resumeItem(in: folder)?.id == ids[2],
                       "skip the watched second episode, even when browsing another folder")
        }

        try await finishFirst()
        let beforeCountdown = UPnP.commands
        let started = store.nextEpisodeCountdown!.countdownStart
        try await Task.sleep(for: .milliseconds(150))
        try expect(store.phase == .ended && UPnP.commands == beforeCountdown, "countdown did not start early")
        try await until("ten-second countdown automatically plays the proposed episode", seconds: 12) {
            store.currentID == ids[2] && store.phase == .playing
        }
        try expect(Date().timeIntervalSince(started) >= 9.9 &&
                   Array(UPnP.commands.dropFirst(beforeCountdown.count)) == ["load Third", "play"] &&
                   store.selectedFolderID == other, "autoplay stays on its TV and in its folder")
        UPnP.actual.state = "STOPPED"
        UPnP.actual.position = 100
        try await until("last episode ends without wrapping or crossing folders") { store.phase == .ended }
        try expect(store.nextEpisodeCountdown == nil && store.resumeItem(in: folder) == nil, "no next episode after the last row")
        store.setWatched(false, for: ids[2])

        try await finishFirst()
        let beforeCancel = UPnP.commands
        let canceled = store.nextEpisodeTask
        store.cancelNextEpisode()
        await canceled?.value
        try expect(store.nextEpisodeCountdown == nil && store.phase == .ended && UPnP.commands == beforeCancel,
                   "cancel leaves the TV idle and releases the timer")

        try await finishFirst()
        store.playNextEpisodeNow()
        try await until("play now bypasses the delay") { store.currentID == ids[2] && store.phase == .playing }
        store.stopPlayback()
        await store.commandTail?.value

        try await finishFirst()
        store.setFolderSettings(.init(nextEpisode: .immediately), in: folder)
        try await until("an immediate folder override takes effect during the countdown") {
            store.currentID == ids[2] && store.phase == .playing
        }
        store.stopPlayback()
        await store.commandTail?.value
        store.setFolderSettings(.init(nextEpisode: .afterCountdown), in: folder)

        try await finishFirst()
        let beforeForeign = UPnP.commands
        UPnP.actual = RendererStatus(state: "PLAYING", position: 5, duration: 200, uri: URL(string: "http://localhost/other"))
        store.playNextEpisodeNow()
        await store.commandTail?.value
        try expect(UPnP.commands == beforeForeign && !store.requiresTakeover && store.phase == .ended,
                   "another programme started during the countdown is left alone")

        try await finishFirst()
        let beforePrepare = UPnP.commands
        FileServer.statusAfterPublication = RendererStatus(state: "STOPPED", position: 0, duration: 200,
                                                         uri: URL(string: "http://localhost/other"))
        store.playNextEpisodeNow()
        await store.commandTail?.value
        try expect(UPnP.commands == beforePrepare && !store.requiresTakeover && store.phase == .ended,
                   "a different programme loaded during preparation is preserved even when stopped")

        try await finishFirst()
        store.play(elsewhere)
        try await until("an explicit start cancels the old countdown") { store.currentID == elsewhere && store.phase == .playing }
        try expect(store.nextEpisodeCountdown == nil, "no timer can replace a manually started film")
        store.stopPlayback()
        await store.commandTail?.value

        try await finishFirst()
        store.setFolderSettings(.init(), in: folder)
        try expect(store.nextEpisodeCountdown == nil && store.phase == .ended, "restoring an inherited Stop cancels a running countdown")
        store.setFolderSettings(.init(nextEpisode: .afterCountdown), in: folder)
        try await finishFirst()
        store.selectFolder(folder)
        let beforeEdit = UPnP.commands
        store.setWatched(false, for: ids[1])
        try expect(store.phase == .ended && store.nextEpisodeCountdown == nil && store.nextEpisodeTask == nil &&
                   UPnP.commands == beforeEdit, "making an earlier episode unwatched immediately retires the stale proposal")

        // Put the second episode after the proposed third one, then move it back during the countdown.
        store.move(from: IndexSet(integer: 1), to: 3)
        try await finishFirst()
        let beforeMove = UPnP.commands
        store.move(from: IndexSet(integer: 2), to: 1)
        try expect(store.phase == .ended && store.nextEpisodeCountdown == nil && store.nextEpisodeTask == nil &&
                   UPnP.commands == beforeMove, "reordering a different unwatched episode before the proposal retires it immediately")
        store.setWatched(true, for: ids[1])
        try await finishFirst()
        store.remove([ids[2]])
        try expect(store.nextEpisodeCountdown == nil && store.nextEpisodeTask == nil, "deleting the suggested episode cancels its timer")
        store.setWatched(false, for: ids[1])
        UPnP.actual = idleTV
        store.play(ids[0])
        try await until("first episode started before quit") { store.phase == .playing }
        UPnP.actual.state = "STOPPED"
        UPnP.actual.position = 100
        try await until("quit during countdown") { store.nextEpisodeCountdown?.nextID == ids[1] }
        let beforeQuit = UPnP.commands
        let pending = store.nextEpisodeTask
        store.shutdown()
        await pending?.value
        try expect(store.nextEpisodeCountdown == nil && UPnP.commands == beforeQuit, "quitting during countdown sends no TV commands")
        print("PASS per-folder autoplay, countdown expiry, immediate play, cancel, skipped watched rows, foreign TV ownership and deletion")
    }

    private static func checkStopDuringAutoplayFallback(in root: URL, delayedRejection: Bool) async throws {
        let mode = delayedRejection ? "decoder" : "load"
        let store = PlayerStore(libraryURL: root.appendingPathComponent("autoplay-stop-\(mode).json"))
        defer {
            UPnP.didLoad = nil
            UPnP.rejectLoads = 0
            UPnP.failNextDecoder = false
            MediaTools.delaySubtitlePreparation = false
            store.shutdown()
        }
        let first = root.appendingPathComponent("Autoplay first \(mode).mp4")
        let second = root.appendingPathComponent("Autoplay second \(mode).mp4")
        for file in [first, second] { try Data([1]).write(to: file) }
        store.add([first, second])
        try await until("import autoplay fallback fixtures") { store.items.count == 2 }
        let ids = store.items.map(\.id)
        store.device = UPnP.receiver
        store.preferences.nextEpisode = .immediately
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        store.play(ids[0])
        try await until("start before autoplay fallback") { store.phase == .playing }
        UPnP.actual.position = 98
        try await until("sample before autoplay fallback") { store.confirmedPosition == 98 }

        let title = second.deletingPathExtension().lastPathComponent
        UPnP.didLoad = { loaded in
            if loaded == title { MediaTools.delaySubtitlePreparation = true }
        }
        let before = UPnP.commands.count
        if delayedRejection { UPnP.failNextDecoder = true }
        else { UPnP.rejectLoads = 1 }
        UPnP.actual.position = 100
        UPnP.actual.state = "STOPPED"
        try await until("hold autoplay retry preparation") {
            store.phase == .preparing && MediaTools.delaySubtitlePreparation &&
                (!delayedRejection || store.loadingRequest?.rejectedStartupRetry == true)
        }

        // A renderer may start decoding after a failed Load. A foreign URI could
        // instead appear during delayed retry preparation and must be left alone.
        let foreign = URL(string: "http://localhost/other-autoplay-video")!
        if delayedRejection { UPnP.actual.uri = foreign }
        UPnP.actual.state = "PLAYING"
        store.preferences.nextEpisode = .stop
        MediaTools.delaySubtitlePreparation = false
        try await until("cancel autoplay retry") { store.phase == .ended && store.loadingRequest == nil }
        await store.commandTail?.value
        let commands = Array(UPnP.commands.dropFirst(before))
        let expected = ["load " + title, delayedRejection ? "play" : "stop"]
        try expect(commands == expected && store.hosted == nil && store.currentID == ids[0] &&
                   store.item(ids[0])?.watched == true && store.item(ids[1])?.watched == false &&
                   store.resumeItem(in: nil)?.id == ids[1], "Stop cancels autoplay fallback without changing either episode's history")
        if delayedRejection {
            try expect(UPnP.actual.uri == foreign && UPnP.actual.state == "PLAYING", "autoplay cancellation leaves a foreign URI playing")
        }
        print("PASS Stop during autoplay \(mode) fallback preserves history and receiver ownership")
    }
}
