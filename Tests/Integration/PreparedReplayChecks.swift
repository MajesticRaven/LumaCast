import Foundation

extension SessionChecks {
    static func checkPreparedReplay(in root: URL) async throws {
        let store = PlayerStore(libraryURL: root.appendingPathComponent("test-replay.json"))
        MediaTools.temporaryCopiesIn = root
        defer { store.shutdown(); MediaTools.temporaryCopiesIn = nil }
        let video = root.appendingPathComponent("repeat.avi")
        try Data([0]).write(to: video)
        store.add([video])
        try await until("AVI imported") { store.selection != nil }
        guard let id = store.selection else { throw CheckError.failure("missing AVI selection") }
        store.selectDevice(UPnP.receiver)
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: nil, uri: nil)

        func start() async throws -> (URL, URL) {
            store.play(id)
            try await until("prepared AVI is playing") { store.phase == .playing }
            guard let film = store.hosted else { throw CheckError.failure("missing prepared AVI") }
            try expect(film.prepared.url != video, "prepared a separate AVI copy")
            return (film.prepared.url, film.url)
        }
        func stop() async {
            store.stopPlayback()
            await store.commandTail?.value
        }
        let (first, firstURI) = try await start()
        let previousServer = store.hosted?.server
        store.stopPlayback()
        try expect(previousServer?.publishedURL == nil, "Stop left the old URL published while awaiting the TV")
        await store.commandTail?.value
        let direct = root.appendingPathComponent("direct-replay.mp4")
        try Data([1]).write(to: direct)
        store.add([direct])
        try await until("direct file imported") { store.items.contains { $0.url == direct } }
        store.play(store.items.first { $0.url == direct }?.id)
        try await until("direct file playing") { store.phase == .playing && store.hosted?.prepared.url == direct }
        await stop()
        let (reused, secondURI) = try await start()
        try expect(first == reused && secondURI != firstURI, "direct playback retains the previous copy for a fresh TV session")
        await stop()
        try Data([0, 1]).write(to: video)
        let (afterEdit, _) = try await start()
        try expect(afterEdit != first && !FileManager.default.fileExists(atPath: first.path), "reject changed original and release stale copy")
        await stop()
        try Data([2]).write(to: afterEdit)
        let (afterOutputEdit, _) = try await start()
        try expect(afterOutputEdit != afterEdit, "reject changed prepared output")
        await stop()
        store.setSubtitlesEnabled(true, for: id)
        let (afterSettings, _) = try await start()
        try expect(afterSettings != afterOutputEdit, "reject changed subtitle settings")
        await stop()
        let captions = root.appendingPathComponent("replay.srt")
        try Data([1]).write(to: captions)
        store.setExternalSubtitle(captions, for: id)
        try await until("SRT attachment updated") { store.item(id)?.externalSubtitle?.url == captions }
        let (withSRT, _) = try await start()
        try expect(withSRT != afterSettings, "reject changed subtitle attachment")
        await stop()
        try Data([1, 2]).write(to: captions)
        let (withUpdatedSRT, _) = try await start()
        try expect(withUpdatedSRT != withSRT, "reject changed subtitle contents at the same path")
        if let film = store.hosted {
            let tooSmall = RecentPreparation(byteLimit: 1)
            _ = await tooSmall.remember(film)?.value
            let oversize = await tooSmall.take(for: film.source.preparationSettings, device: film.device)
            try expect(oversize == nil, "size limit")
            let shortLived = RecentPreparation(lifetime: .milliseconds(10))
            _ = await shortLived.remember(film)?.value
            try await Task.sleep(for: .milliseconds(60))
            let expired = await shortLived.take(for: film.source.preparationSettings, device: film.device)
            try expect(expired == nil, "cache expires while idle")
            try await checkPreparedCopyCapacity(film)
        }
        await stop()
        store.shutdown()
        try expect(!FileManager.default.fileExists(atPath: withUpdatedSRT.path), "quit removes the cached file")
        print("PASS reuse prepared AVI, fresh HTTP session, invalidate changes, size and time bounds, clean shutdown")
        try await checkFallbackReplay(in: root)
    }

    private static func checkPreparedCopyCapacity(_ film: HostedFilm) async throws {
        var freeBytes: Int64 = .max
        let cache = RecentPreparation(availableDiskBytes: { _ in freeBytes })
        let settings = film.source.preparationSettings
        let output = film.source.media.url
        let sparse = try FileHandle(forWritingTo: output)
        let originalSize = try sparse.seekToEnd()
        defer {
            try? sparse.truncate(atOffset: originalSize)
            try? sparse.close()
            film.source.preparedRevision = try? MediaTools.fileRevision(output)
        }
        let gib: UInt64 = 1_024 * 1_024 * 1_024
        try sparse.truncate(atOffset: 4 * gib + gib / 2)
        film.source.preparedRevision = try MediaTools.fileRevision(output)
        _ = await cache.remember(film)?.value
        let retained = await cache.take(for: settings, device: film.device)
        try expect(retained === film.source, "reuse a 4.5 GiB episode")
        freeBytes = 0
        _ = await cache.remember(film)?.value
        freeBytes = .max
        let rejected = await cache.take(for: settings, device: film.device)
        try expect(rejected == nil, "low disk space prevents retention")
        _ = await cache.remember(film)?.value
        freeBytes = 0
        let evicted = await cache.take(for: settings, device: film.device)
        try expect(evicted == nil, "falling free space evicts a retained episode")
        freeBytes = .max
        try sparse.truncate(atOffset: 6 * gib + 1)
        film.source.preparedRevision = try MediaTools.fileRevision(output)
        _ = await cache.remember(film)?.value
        let oversized = await cache.take(for: settings, device: film.device)
        try expect(oversized == nil, "copies over 6 GiB are released")
    }

    private static func checkFallbackReplay(in root: URL) async throws {
        for name in ["load-rejection.mp4", "decoder-rejection.mp4", "samsung-decoder.avi"] {
            let video = root.appendingPathComponent(name)
            try Data([0]).write(to: video)
            let store = PlayerStore(libraryURL: root.appendingPathComponent(name + ".json"))
            defer { store.shutdown() }
            store.add([video])
            try await until("fallback source imported") { store.selection != nil }
            guard let id = store.selection else { throw CheckError.failure("missing fallback source") }
            let samsungCopy = video.pathExtension == "avi"
            store.selectDevice(UPnP.receiver)
            UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: nil, uri: nil)
            UPnP.rejectLoads = name == "load-rejection.mp4" ? 1 : 0
            UPnP.failNextDecoder = name != "load-rejection.mp4"
            store.play(id)
            try await until("accepted automatic fallback " + name, seconds: 9) {
                guard let film = store.hosted else { return false }
                return store.phase == .playing && film.prepared.url != video && film.isSamsungCompatibilityCopy == samsungCopy
            }
            let accepted = store.hosted!.prepared.url
            store.stopPlayback()
            await store.commandTail?.value

            let preparations = MediaTools.subtitleRequests.count
            store.play(id)
            try await until("replay after fallback") { store.phase == .playing }
            try expect(store.hosted?.prepared.url == accepted && store.hosted?.isSamsungCompatibilityCopy == samsungCopy
                       && MediaTools.subtitleRequests.count == preparations, "normal Play reuses the actual accepted fallback " + name)
            store.stopPlayback()
            await store.commandTail?.value

            store.playOriginal(id)
            try await until("original after cached fallback") { store.phase == .playing }
            try expect(store.hosted?.prepared.url == video && store.hosted?.isSamsungCompatibilityCopy == false,
                       "explicit Original bypasses remembered fallback " + name)
        }
        print("PASS replay after immediate load rejection, decoder rejection and Samsung H.264 fallback; explicit Original bypasses cache")
    }
}
