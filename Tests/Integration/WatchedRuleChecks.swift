import Foundation

extension SessionChecks {
    static func checkWatchedRule(in root: URL) async throws {
        let database = root.appendingPathComponent("watched-rule.json")
        let store = PlayerStore(libraryURL: database)
        let formerDuration = MediaTools.probeDuration
        MediaTools.probeDuration = 600
        defer {
            store.shutdown()
            MediaTools.probeDuration = formerDuration
            UPnP.online = true
        }
        let folder = store.createFolder(named: "Watched rule")!
        let episodes = (1...3).map { root.appendingPathComponent("credits-\($0).mp4") }
        for url in episodes { try Data([0]).write(to: url) }
        store.add(episodes)
        try await until("episodes imported for watched rule") { store.items.count == 3 }
        let ids = store.items.map(\.id)
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        store.selectDevice(UPnP.receiver)
        func play(_ id: UUID) async throws {
            store.play(id)
            try await until("episode starts for watched rule") { store.currentID == id && store.phase == .playing }
        }
        func pause(at time: Double) async throws {
            UPnP.actual.position = time
            store.togglePause()
            try await until("receiver confirms paused clock") { store.phase == .paused && store.confirmedPosition == time }
        }
        func stop() async {
            store.stopPlayback()
            await store.commandTail?.value
        }

        try await play(ids[0])
        try await pause(at: 490)
        await stop()
        try expect(store.item(ids[0])?.watched == false && store.resumeItem(in: folder)?.position == 490,
                   "default Stop inside credits preserves the episode and its time")
        store.preferences.watchedRule = .lastTwoMinutes
        try await play(ids[0])
        try await pause(at: 479)
        // A slider preview is display-only.
        store.position = 590
        await stop()
        try expect(store.item(ids[0])?.watched == false && store.resumeItem(in: folder)?.position == 479,
                   "outside the two-minute boundary even when the UI shows a later position")
        try await play(ids[0])
        try await pause(at: 480)
        try expect(store.item(ids[0])?.watched == false, "pausing in the credits leaves the episode open")
        let beforeStop = UPnP.commands.count
        store.selectFolder(nil)
        await stop()
        try expect(store.item(ids[0])?.watched == true && store.item(ids[0])?.position == 0 &&
                   store.resumeItem(in: folder)?.id == ids[1] && store.resumeItem(in: nil) == nil &&
                   UPnP.commands.dropFirst(beforeStop) == ["stop"],
                   "Stop at exactly two minutes advances only the playing folder without launching its next file")
        store.selectFolder(folder)
        try await play(ids[1])
        UPnP.actual.position = 510
        try await until("confirmed credits position before remote Stop") { store.confirmedPosition == 510 }
        let beforeRemote = UPnP.commands
        UPnP.actual.state = "STOPPED"
        try await until("remote Stop completes the episode") { store.phase == .ended }
        try expect(store.item(ids[1])?.watched == true && store.resumeItem(in: folder)?.id == ids[2] &&
                   UPnP.commands == beforeRemote, "remote Stop with retained URI and positive clock advances the bookmark only")

        MediaTools.probeDuration = 50
        try await play(ids[2])
        try await pause(at: 1)
        await stop()
        try expect(store.item(ids[2])?.watched == false, "stopping just after opening a short video preserves it")
        try await play(ids[2])
        UPnP.actual.position = 38
        try await until("short episode has reached its ending") { store.confirmedPosition == 38 }
        UPnP.actual.state = "STOPPED"
        UPnP.actual.position = 0
        try await until("TV resets clock on Stop") { store.phase == .paused }
        try expect(store.item(ids[2])?.watched == false && store.resumeItem(in: folder)?.position == 38,
                   "an ambiguous zero clock on Stop preserves the last positive bookmark")
        await stop()
        try await play(ids[2])
        try await pause(at: 40)
        UPnP.actual.uri = URL(string: "http://127.0.0.1/other-video")!
        let beforeForeign = UPnP.commands
        await stop()
        try expect(store.item(ids[2])?.watched == false && UPnP.commands == beforeForeign,
                   "changing input in the credits does not mark or stop another stream")
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        try await play(ids[2])
        try await pause(at: 42)
        UPnP.online = false
        await stop()
        try expect(store.item(ids[2])?.watched == false, "missing status during Stop never implies completion")
        UPnP.online = true
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        try await play(ids[2])
        try await pause(at: 45)
        store.shutdown()
        let restored = PlayerStore(libraryURL: database)
        defer { restored.shutdown() }
        try expect(restored.item(ids[0])?.watched == true && restored.item(ids[1])?.watched == true &&
                   restored.item(ids[2])?.watched == false && restored.resumeItem(in: folder)?.position == 45,
                   "quit and reopen keep the two completions and the unfinished short episode")
        print("PASS watched rule at the exact credits boundary, app and remote Stop, short video, foreign and offline TV, quit and per-folder history")
    }
}
