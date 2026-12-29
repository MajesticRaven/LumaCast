import Foundation

@main
extension Audit {
    static func main() async {
        await run {
            try await identity()
            try await removal()
            try await frozen()
            try await frozenBoundary()
            try await subtitles()
        }
    }

    private static func player(_ name: String) async throws -> PlayerStore {
        let root = try folder(name)
        let store = PlayerStore(libraryURL: root.appendingPathComponent("db.json"))
        store.add([try file("A.mp4", in: root), try file("B.mp4", in: root)])
        try await wait("two test movies") { store.items.count == 2 }
        UPnP.commands.removeAll()
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        UPnP.addressedReceiver = nil
        UPnP.multicastVisible = true
        MediaTools.subtitleRequests.removeAll()
        MediaTools.delaySubtitlePreparation = false
        store.selectDevice(UPnP.receiver)
        return store
    }

    private static func identity() async throws {
        let replacement = RendererDevice(id: "other", name: "Other", model: "TV",
                                         descriptionURL: UPnP.endpoint, controlURL: UPnP.endpoint)
        let store = try await player("identity")
        defer { store.shutdown() }
        UPnP.multicastVisible = false
        UPnP.addressedReceiver = replacement
        let wrongDevice = L10n.text("A different TV is responding at the previous address.")
        store.refreshDevices()
        await store.discovery?.value
        try require(store.device == nil && store.devices.isEmpty, "Rediscovery retained a different UDN")
        try require(store.message == wrongDevice && UPnP.commands.isEmpty && store.hosted == nil, "Wrong discovery failure")
        UPnP.addressedReceiver = UPnP.receiver
        store.refreshDevices()
        await store.discovery?.value
        try require(store.devices == [UPnP.receiver] && UPnP.commands.isEmpty, "Rediscovery retry")
        UPnP.addressedReceiver = replacement
        store.selectDevice(UPnP.receiver)
        store.play()
        await store.commandTail?.value
        try require(store.device == nil && UPnP.commands.isEmpty, "Idle playback targeted a replacement")
        try require(store.message == wrongDevice && store.hosted == nil && UPnP.actual.uri == nil, "Mismatched idle target")
        UPnP.addressedReceiver = nil
        store.selectDevice(UPnP.receiver)
        UPnP.addressTimeout = true
        store.play()
        await store.commandTail?.value
        try require(UPnP.commands.isEmpty, "Unverified renderer received commands")
        try require(store.message == L10n.text("Couldn’t start the video. Try again.") &&
                    store.hosted == nil && store.device == UPnP.receiver, "Unverified start lost retry")
        UPnP.addressTimeout = false
        let url = URL(string: "http://127.0.0.1:8301/new")!
        let relocated = RendererDevice(id: UPnP.receiver.id, name: "Moved", model: "TV", descriptionURL: url, controlURL: url)
        UPnP.addressedReceiver = relocated
        store.selectDevice(relocated)
        store.play()
        try await wait("retry at same UDN") { store.phase == .playing }
        try require(UPnP.commands == ["load A", "play"] && store.hosted?.device == relocated, "Unexpected retry commands")
        UPnP.addressedReceiver = replacement
        store.togglePause()
        await store.commandTail?.value
        try require(UPnP.commands == ["load A", "play"], "Changed receiver received pause")
        store.shutdown()

        let delayed = try await player("delayed")
        defer { delayed.shutdown() }
        MediaTools.delaySubtitlePreparation = true
        delayed.playRemuxed()
        try await wait("delayed preparation") { !MediaTools.subtitleRequests.isEmpty }
        UPnP.addressedReceiver = replacement
        MediaTools.delaySubtitlePreparation = false
        await delayed.commandTail?.value
        try require(UPnP.commands.isEmpty, "Delayed load crossed UDN")
        UPnP.holdDiscoveryOpen = true
        delayed.refreshDevices()
        let stale = delayed.discovery
        await Task.yield()
        delayed.selectDevice(replacement)
        UPnP.holdDiscoveryOpen = false
        await stale?.value
        try require(delayed.device == replacement, "Old discovery displaced explicit selection")

        let recovery = try await player("recovery")
        defer { recovery.shutdown() }
        recovery.play()
        try await wait("initial stream") { recovery.phase == .playing }
        guard let film = recovery.hosted else { throw Failure("No stream to recover") }
        UPnP.addressedReceiver = replacement
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        let checks = UPnP.addressedChecks
        recovery.startRecovery(film, ticket: recovery.invalidate())
        try await wait("receiver recovery check") { UPnP.addressedChecks > checks }
        try await Task.sleep(for: .milliseconds(300))
        try require(UPnP.commands == ["load A", "play"], "Recovery crossed UDN")
        try require(recovery.phase == .reconnecting && recovery.message == L10n.text("Reconnecting…") &&
                    recovery.hosted === film && UPnP.actual.uri == nil, "Recovery lost session during mismatch")
        UPnP.addressedReceiver = nil
        try await wait("recovery identity retry") { recovery.phase == .playing }
        try require(recovery.hosted === film && film.device == UPnP.receiver && UPnP.actual.uri == film.url &&
                    UPnP.commands == ["load A", "play", "load A", "play"], "Recovery command count or ownership")
        print("PASS LC-01 zero commands to replacement on refresh, idle, pause, delayed preparation and recovery, timeout retry and stale discovery")
    }

    private static func removal() async throws {
        for action in ["A", "B", "cancel"] {
            let store = try await player("remove-\(action)")
            defer { store.shutdown() }
            let a = store.items[0].id, b = store.items[1].id
            store.play(a)
            try await wait("A active") { store.phase == .playing && store.currentID == a }
            let before = MediaTools.subtitleRequests.count
            MediaTools.delaySubtitlePreparation = true
            store.playRemuxed(b)
            try await wait("B pending") { store.loadingRequest?.id == b && MediaTools.subtitleRequests.count > before }
            try require(store.currentID == a && store.pendingStart == nil, "Pending B stole A or requested takeover")
            let work = store.commandTail
            if action == "cancel" { store.cancelPreparation() }
            else { store.remove([action == "A" ? a : b]) }
            MediaTools.delaySubtitlePreparation = false
            await work?.value
            await store.commandTail?.value
            let expected = action == "A" ? b : a
            try await wait("survivor \(action)") { store.currentID == expected && store.phase == .playing }
            try await Task.sleep(for: .milliseconds(200))
            let commands = action == "A" ? ["load A", "play", "stop", "load B", "play"] : ["load A", "play"]
            try require(UPnP.commands == commands, "Unexpected dispatch after \(action): \(UPnP.commands)")
            try require(store.loadingRequest == nil && store.preparationProgress == nil && store.hosted?.id == expected,
                        "Stale progress or publication")
        }
        let retry = try await player("failed-switch")
        defer { retry.shutdown() }
        let a = retry.items[0].id, b = retry.items[1].id
        retry.play(a)
        try await wait("running before failed switch") { retry.phase == .playing }
        MediaTools.delaySubtitlePreparation = true
        MediaTools.preparationFailure = PlayerStore.PlaybackError("B preparation failed")
        retry.playRemuxed(b)
        try await wait("preparing before removal") { retry.loadingRequest?.id == b && MediaTools.subtitleRequests.count == 2 }
        retry.remove([a])
        MediaTools.delaySubtitlePreparation = false
        await retry.commandTail?.value
        try require(retry.phase == .failed && retry.message == "B preparation failed" && retry.item(a) == nil &&
                    retry.currentID == nil && retry.loadingRequest == nil && retry.pendingStart == nil &&
                    UPnP.commands == ["load A", "play", "stop"], "Failed switch state or late command: \(UPnP.commands)")
        MediaTools.preparationFailure = nil
        retry.playRemuxed(b)
        try await wait("retry B") { retry.phase == .playing && retry.currentID == b }
        try require(retry.pendingStart == nil && retry.loadingRequest == nil && retry.hosted?.id == b &&
                    UPnP.commands == ["load A", "play", "stop", "load B", "play"], "B retry duplicated commands")
        print("PASS LC-07 remove A starts B once, remove B or cancel keeps A, no late playback")
    }

    private static func subtitles() async throws {
        let store = try await player("subtitles")
        defer { store.shutdown(); MediaTools.temporaryCopiesIn = nil }
        MediaTools.temporaryCopiesIn = directory
        let id = store.items[0].id
        let srt = try file("A.srt", bytes: Data("A".utf8))
        store.setExternalSubtitle(srt, for: id)
        await store.subtitleChecks[id]?.value
        store.setSubtitlesEnabled(true, for: id)
        store.play(id)
        try await wait("subtitled playback") { store.phase == .playing }
        UPnP.actual.position = 12
        try await wait("confirmed position") { store.confirmedPosition == 12 }
        let success = L10n.text("Subtitles updated.")
        let playingCount = MediaTools.subtitleRequests.count
        let firstCopy = store.hosted?.prepared.url
        let handle = try FileHandle(forWritingTo: srt)
        try handle.write(contentsOf: Data("X".utf8))
        try handle.close()
        let edited = try MediaTools.fileRevision(srt)
        let commands = UPnP.commands
        let applied = store.item(id)?.externalSubtitle?.revision
        try require(applied != nil && applied != edited, "SRT revision fixture")
        MediaTools.invalidSubtitleChoice = srt
        store.setExternalSubtitle(srt, for: id)
        await store.subtitleChecks[id]?.value
        try require(store.subtitleSelectionError?.episode == id && store.subtitleSelectionError?.text == "Не удалось определить кодировку субтитров." &&
                    store.item(id)?.externalSubtitle?.revision == applied && store.hosted?.prepared.url == firstCopy &&
                    UPnP.commands == commands && MediaTools.subtitleRequests.count == playingCount, "Invalid SRT changed selection or playback")
        MediaTools.invalidSubtitleChoice = nil
        store.setExternalSubtitle(srt, for: id)
        try await wait("in-place SRT edit during playback") {
            store.phase == .playing && store.hosted?.source.preparationSettings?.subtitleRevision == edited &&
            store.message == success
        }
        try require(MediaTools.subtitleRequests.count == playingCount + 1 && store.hosted?.prepared.url != firstCopy &&
                    store.confirmedPosition == 12 && UPnP.actual.position == 12 && UPnP.actual.state == "PLAYING",
                    "In-place SRT edit did not rebuild once and resume at 12s")
        store.togglePause()
        try await wait("paused") { store.phase == .paused }
        let count = MediaTools.subtitleRequests.count
        let oldURL = store.hosted?.prepared.url
        try Data("B".utf8).write(to: srt, options: .atomic)
        let revision = try MediaTools.fileRevision(srt)
        let before = UPnP.commands
        MediaTools.preparationFailure = PlayerStore.PlaybackError("Subtitle mux failed")
        store.setExternalSubtitle(srt, for: id)
        await store.subtitleChecks[id]?.value
        await store.commandTail?.value
        try require(store.subtitleSelectionError?.episode == id && store.subtitleSelectionError?.text == "Subtitle mux failed" &&
                    store.message == "Subtitle mux failed" && store.item(id)?.externalSubtitle?.revision == edited &&
                    store.hosted?.source.preparationSettings?.subtitleRevision == edited && store.hosted?.prepared.url == oldURL &&
                    store.phase == .paused && store.confirmedPosition == 12 && UPnP.commands == before &&
                    MediaTools.subtitleRequests.count == count + 1, "Failed SRT mux changed applied playback")
        MediaTools.preparationFailure = nil
        let retried = MediaTools.subtitleRequests.count
        MediaTools.delaySubtitlePreparation = true
        store.setExternalSubtitle(srt, for: id)
        try await wait("SRT reload") { MediaTools.subtitleRequests.count > retried }
        try require(store.message != success, "Success before new bytes published")
        MediaTools.delaySubtitlePreparation = false
        try await wait("SRT applied") {
            store.phase == .paused && store.hosted?.source.preparationSettings?.subtitleRevision == revision
        }
        try require(store.hosted?.prepared.url != oldURL && store.confirmedPosition == 12 &&
                    UPnP.actual.state == "PAUSED_PLAYBACK" && UPnP.actual.position == 12, "Reload lost paused clock")
        try await wait("SRT success confirmation") { store.message == success }
        store.setExternalSubtitle(srt, for: id)
        await store.subtitleChecks[id]?.value
        await store.commandTail?.value
        try require(MediaTools.subtitleRequests.count == retried + 1 && store.subtitleSelectionError == nil &&
                    store.item(id)?.externalSubtitle?.revision == revision &&
                    UPnP.commands.dropFirst(before.count).filter { $0 == "load A" }.count == 1, "Unchanged SRT prepared twice")
        print("PASS LC-08 same-size SRT edit and atomic replacement each rebuilt once, playing and paused at 12s")
    }

    private static func frozen() async throws {
        let store = try await player("frozen")
        defer { store.shutdown() }
        store.play()
        try await wait("restart fixture") { store.phase == .playing }
        guard let old = store.hosted?.url else { throw Failure("No active URI") }
        UPnP.actual.position = 7
        try await wait("playing clock") { store.confirmedPosition == 7 }
        FileServer.activeTransfer = old
        try await Task.sleep(for: .seconds(23))
        try require(!store.canRestartStream && store.phase == .buffering, "Body transfer treated as frozen")
        FileServer.activeTransfer = nil
        try await wait("freeze after body stopped") { store.canRestartStream && store.phase == .failed }
        try require(store.confirmedPosition == 7 && FileServer.reachable, "Lost clock or unreachable fixture")
        store.restartStream()
        try await wait("restart with fresh URI") { store.phase == .playing && store.hosted?.url != old }
        try require(store.confirmedPosition == 7 && !store.canRestartStream && UPnP.actual.position == 7 &&
                    UPnP.commands.filter { $0 == "load A" }.count == 2, "Restart did not resume exactly once")
        print("PASS LC-11 reachable frozen clock, body suppresses warning at 23s, restart once at 7s")
    }
}

extension Audit {
    private static func frozenBoundary() async throws {
        for end in [20.0, 20.001] {
            let store = try await player("freeze-\(end)")
            defer { store.shutdown() }
            var uptime = 100.0
            var observations = 0
            store.playbackUptime = { observations += 1; return uptime }
            store.play()
            try await wait("owned initial report") { store.phase == .playing }
            UPnP.actual.position = 7
            try await wait("sample before freeze") { store.confirmedPosition == 7 }
            let initial = store.hosted?.url
            for (elapsed, phase) in [(3.999, PlaybackPhase.playing), (4.0, .buffering), (4.001, .buffering),
                                     (19.999, .buffering), (end, .failed)] {
                let prior = observations
                uptime = 100 + elapsed
                try await wait("next poll at \(elapsed)") { observations > prior }
                try require(store.phase == phase && store.canRestartStream == (phase == .failed) &&
                            store.confirmedPosition == 7 && UPnP.actual.uri == initial, "Incorrect freeze transition at \(elapsed)")
            }
            try require(store.message == L10n.text("The TV stopped reading the video. Restart playback or check the connection."),
                        "Missing frozen reading error")
            UPnP.nextLoadError = PlayerStore.PlaybackError("Cannot load replacement")
            store.restartStream()
            await store.commandTail?.value
            try require(store.phase == .failed && store.canRestartStream && store.message == "Cannot load replacement" &&
                        store.confirmedPosition == 7 && UPnP.actual.uri == initial &&
                        UPnP.commands == ["load A", "play", "stop", "load A"], "Failed restart lost retry or position: \(UPnP.commands)")
            store.restartStream()
            try await wait("retry failed restart") { store.phase == .playing }
            try require(!store.canRestartStream && store.confirmedPosition == 7 && UPnP.actual.position == 7 &&
                        store.hosted?.url == UPnP.actual.uri && UPnP.actual.uri != initial &&
                        UPnP.commands == ["load A", "play", "stop", "load A", "load A", "play", "seek"], "Restart replay: \(UPnP.commands)")
        }
        print("Frozen clock before, at and after 4s and 20s, failed replacement and retry")
    }
}
