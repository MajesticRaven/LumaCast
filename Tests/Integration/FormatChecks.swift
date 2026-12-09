import Foundation

/// The production player publishes to localhost. Only AVTransport is simulated.
@main
enum FormatChecks {
    struct Failure: LocalizedError {
        var errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    @MainActor
    private static func wait(_ name: String, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !ready() {
            guard .now < deadline else { throw Failure("Timed out: " + name) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let t = start.duration(to: .now).components
        return Int(t.seconds * 1000 + t.attoseconds / 1_000_000_000_000_000)
    }

    private static func range(_ value: String, from url: URL, session: URLSession,
                              in file: URL, expectedType: String, suffix: Bool) async throws {
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        request.setValue(value, forHTTPHeaderField: "Range")
        let (data, response) = try await session.data(for: request)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        guard length >= 128 else { throw Failure("Unexpectedly small movie") }
        let offset = suffix ? length - 128 : 0
        try handle.seek(toOffset: offset)
        guard let http = response as? HTTPURLResponse, http.statusCode == 206,
              http.mimeType == expectedType, http.value(forHTTPHeaderField: "Content-Range") == "bytes \(offset)-\(offset + 127)/\(length)",
              data.count == 128, data == (try handle.read(upToCount: 128)) else {
            throw Failure("Bad HTTP response or wrong movie bytes for " + value)
        }
    }

    private static func decode(_ url: URL, stream: String, at seconds: Double? = nil) async throws {
        let ffmpeg = try MediaTools.executable("ffmpeg")
        var args = ["-nostdin", "-v", "error", "-xerror"]
        if let seconds { args += ["-ss", String(seconds)] }
        args += ["-i", url.absoluteString, "-map", "0:\(stream):0", "-frames:\(stream)", "1",
                 "-threads", "1", "-f", "framemd5", "pipe:1"]
        let output = try await ToolCommand.run(ffmpeg, args, timeout: 15)
        let frames = String(decoding: output, as: UTF8.self).split(separator: "\n").filter { !$0.hasPrefix("#") }
        guard frames.count == 1 else { throw Failure("No decoded \(stream) frame at \(seconds ?? 0)") }
    }

    private static func h264Digest(_ url: URL) async throws -> Data {
        let ffmpeg = try MediaTools.executable("ffmpeg")
        return try await ToolCommand.run(ffmpeg, ["-nostdin", "-v", "error", "-i", url.absoluteString, "-map", "0:v:0",
                                                 "-c:v", "copy", "-bsf:v", "h264_mp4toannexb",
                                                 "-f", "streamhash", "-hash", "sha256", "pipe:1"], timeout: 15)
    }

    @MainActor
    private static func play(_ item: QueueItem, in store: PlayerStore, session: URLSession, rejectingOriginal: Bool = false) async throws {
        let newProbe = store.item(item.id)?.info == nil && store.activeProbe != item.id
        let start = ContinuousClock.now
        let previousCommands = UPnP.commands.count
        store.play(item.id)
        try await wait("Play") { store.phase == .failed || store.phase == .playing && store.hosted?.id == item.id }
        guard store.phase == .playing, let film = store.hosted, let url = UPnP.actual.uri, url == film.url,
              url.host == "127.0.0.1", let info = store.item(item.id)?.info else {
            throw Failure("Player did not publish media: " + store.message)
        }
        let prepared = film.prepared
        let name = item.url.lastPathComponent
        if rejectingOriginal {
            let loads = UPnP.commands.dropFirst(previousCommands).filter { $0.hasPrefix("load ") }.count
            guard (2...3).contains(loads), film.isSamsungCompatibilityCopy, film.mimeType == "video/mp4",
                  prepared.mediaInfo.videoCodec == "h264", prepared.mediaInfo.audioTracks.first?.codec == "aac" else {
                throw Failure("Receiver rejection did not produce a bounded H.264/AAC fallback")
            }
        } else if name == "old-audio.mkv" {
            guard prepared.isRemuxed, !film.isSamsungCompatibilityCopy, info.audioTracks.first?.codec == "wmav1",
                  prepared.mediaInfo.videoCodec == "h264", prepared.mediaInfo.audioTracks.first?.codec == "aac" else {
                throw Failure("Legacy WMA should be converted to AAC while copying the H.264 track")
            }
        } else if name == "sample.avi" || name == "sample.divx" {
            guard prepared.isRemuxed, !film.isSamsungCompatibilityCopy, prepared.mediaInfo.videoCodec == info.videoCodec else {
                throw Failure("Xvid/DivX should keep the video bitstream")
            }
        } else if name != "prores.mov", prepared.url != item.url {
            throw Failure("Unnecessary preparation for an accepted original")
        }
        if item.url.lastPathComponent == "prores.mov" {
            guard info.transfer == "bt709", film.isSamsungCompatibilityCopy, prepared.mediaInfo.videoCodec == "h264",
                  prepared.mediaInfo.audioTracks.first?.codec == "aac", prepared.mediaInfo.transfer == info.transfer else {
                throw Failure("SDR ProRes did not produce an H.264/AAC compatibility copy with its transfer function")
            }
        }
        // These demuxers share family names in FFprobe. Container tags and the
        // elementary bitstream must take precedence over the filename.
        let expectedMIME = ["sample.3gp": "video/3gpp", "sample.3g2": "video/3gpp2", "mp4-renamed.mov": "video/mp4",
                            "sample.qt": "video/quicktime", "sample.3gpp": "video/3gpp", "sample.3gpp2": "video/3gpp2",
                            "sample.tp": "video/mp2t", "sample.trp": "video/mp2t", "sample.mpe": "video/mpeg", "sample.m1v": "video/mpeg",
                            "sample.mov": "video/quicktime", "sample.f4v": "video/mp4", "elementary.m4v": "video/mp4v-es",
                            "sample.asf": "video/x-ms-asf", "sample.wmv": "video/x-ms-wmv", "sample.dv": "video/dv",
                            "sample.ivf": "video/x-ivf", "sample.mxf": "application/mxf", "sample.rm": "application/vnd.rn-realmedia"]
        if let expected = expectedMIME[item.url.lastPathComponent], info.mimeType != expected {
            throw Failure("Expected source MIME \(expected), got \(info.mimeType)")
        }
        guard prepared.mediaInfo.width == info.width, prepared.mediaInfo.height == info.height,
              prepared.mediaInfo.subtitleTracks.isEmpty else { throw Failure("Unexpected output picture or captions") }
        let picturesOnly = ["m1v", "m2v", "264", "h264", "hevc", "h265", "265", "ivf"].contains(item.url.pathExtension)
            || item.url.lastPathComponent == "elementary.m4v"
        if !picturesOnly || item.url.pathExtension == "ivf" {
            guard (3.5...4.5).contains(prepared.duration) else { throw Failure("Incorrect duration for a four-second fixture") }
        } else if prepared.duration != 0 {
            throw Failure("An elementary stream without timestamps was given an estimated duration")
        }
        guard info.audioTracks.isEmpty == picturesOnly, prepared.mediaInfo.audioTracks.isEmpty == picturesOnly else {
            throw Failure("Missing or unexpected soundtrack")
        }
        guard !film.mimeType.isEmpty, film.mimeType != "application/octet-stream" else { throw Failure("Missing media MIME type") }
        try await range("bytes=0-127", from: url, session: session, in: prepared.url, expectedType: film.mimeType, suffix: false)
        let firstBytes = milliseconds(since: start)
        try await decode(url, stream: "v")
        let frame = milliseconds(since: start)
        try await range("bytes=-128", from: url, session: session, in: prepared.url, expectedType: film.mimeType, suffix: true)
        if !picturesOnly { try await decode(url, stream: "a") }
        if prepared.duration > 1 { try await decode(url, stream: "v", at: min(1.5, prepared.duration / 2)) }
        if name == "old-audio.mkv" {
            let input = try await h264Digest(item.url)
            let output = try await h264Digest(url)
            guard String(decoding: input, as: UTF8.self).hasPrefix("0,v,SHA256="), input == output else {
                throw Failure("The H.264 packet digest changed during WMA conversion")
            }
        }

        let mode = prepared.url == item.url ? "direct" : (prepared.mediaInfo.videoCodec == info.videoCodec ? "remux" : "transcode")
        print("PASS \(item.url.lastPathComponent) \(info.videoCodec)/\(info.audioTracks.first?.codec ?? "-") -> \(prepared.mediaInfo.videoCodec)/\(prepared.mediaInfo.audioTracks.first?.codec ?? "-") \(film.mimeType) \(mode), 206=\(firstBytes)ms, first frame=\(frame)ms, duration=\(String(format: "%.2f", prepared.duration))s, new probe=\(newProbe)")
        fflush(stdout)
    }

    @MainActor
    static func main() async {
        UserDefaults.standard.register(defaults: [InterfaceLanguage.preferenceKey: InterfaceLanguage.russian.rawValue])
        do {
            try await run()
        } catch {
            fputs("Format checks failed: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    @MainActor
    private static func run() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let folder = root.appendingPathComponent("videos", isDirectory: true)
        let fm = FileManager.default
        let samples = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let extensions = Set(samples.map(\.pathExtension))
        let plist = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
        let dictionary = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
        let types = dictionary?["CFBundleDocumentTypes"] as? [[String: Any]] ?? []
        let finderExtensions = Set(types.flatMap { $0["CFBundleTypeExtensions"] as? [String] ?? [] })
        guard extensions == finderExtensions else { throw Failure("Finder declarations differ from the video fixtures") }
        guard extensions == SeriesDirectoryMonitor.videoExtensions else {
            throw Failure("Fixture/advertised extensions mismatch: \(extensions.symmetricDifference(SeriesDirectoryMonitor.videoExtensions).sorted())")
        }
        // Import a disc-image placeholder alongside playable files. An ISO image is
        // intentionally excluded at the library boundary, before any movie probe.
        try Data("disc image".utf8).write(to: folder.appendingPathComponent("disc.iso"))
        let store = PlayerStore(libraryURL: root.appendingPathComponent("library.json"))
        defer { store.shutdown() }
        store.add([folder])
        try await wait("import") { store.items.count >= samples.count }
        guard Set(store.items.map(\.url)) == Set(samples) else { throw Failure("Folder import lost a movie or added a disc image") }
        store.device = UPnP.receiver
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var failures: [String] = []
        for item in store.items {
            do { try await play(item, in: store, session: session) }
            catch {
                let message = "\(item.url.lastPathComponent): \(error.localizedDescription)"
                failures.append(message)
                fputs("FAIL \(message)\n", stderr)
            }
            store.stopPlayback()
            await store.commandTail?.value
        }
        guard failures.isEmpty else { throw Failure(failures.joined(separator: "\n")) }
        // Only the receiver is restricted here. All remuxing, compatibility encoding,
        // publication and decoding of the replacement resource use production code.
        UPnP.requiredMIME = "video/mp4"
        for name in ["sample.wmv", "sample.flv", "sample.ogv", "vp8.webm", "sample.rm"] {
            guard let item = store.items.first(where: { $0.url.lastPathComponent == name }) else { throw Failure("Missing " + name) }
            do { try await play(item, in: store, session: session, rejectingOriginal: true) }
            catch { throw Failure(name + " after receiver rejection: " + error.localizedDescription) }
            store.stopPlayback()
            await store.commandTail?.value
        }
        UPnP.requiredMIME = nil
        print("PASS five legacy inputs decoded after receiver rejections and bounded H.264/AAC preparation")
        let invalid = root.appendingPathComponent("invalid", isDirectory: true)
        let broken = try fm.contentsOfDirectory(at: invalid, includingPropertiesForKeys: nil)
        store.add([invalid])
        try await wait("invalid file import") { store.items.count == samples.count + broken.count }
        for item in store.items where broken.contains(item.url) {
            let commands = UPnP.commands.count
            store.play(item.id)
            try await wait("error for " + item.url.lastPathComponent) { store.phase == .failed || store.phase == .playing }
            guard store.phase == .failed, !store.message.isEmpty,
                  !UPnP.commands.dropFirst(commands).contains(where: { $0.hasPrefix("load ") }) else {
                throw Failure("Invalid input was sent to the receiver")
            }
            if item.url.lastPathComponent == "encrypted.mp4", !store.message.localizedCaseInsensitiveContains("защищ") {
                throw Failure("Encrypted input did not report copy protection")
            }
            store.stopPlayback()
            await store.commandTail?.value
        }
        guard let good = store.items.first(where: { $0.url.lastPathComponent == "sample.mp4" }) else {
            throw Failure("Missing recovery fixture")
        }
        try await play(good, in: store, session: session)
        store.stopPlayback()
        await store.commandTail?.value
        try await checkPreparedDuration(in: root, next: good.url)
        print("PASS empty, truncated, encrypted and audio-only inputs report an error and subsequent playback succeeds")
        print("PASS \(samples.count) samples, \(extensions.count) file extensions, real media and HTTP with simulated AVTransport")
    }

    @MainActor
    private static func checkPreparedDuration(in root: URL, next: URL) async throws {
        let ffmpeg = try MediaTools.executable("ffmpeg")
        let short = root.appendingPathComponent("duration-short.mp4")
        let audio = root.appendingPathComponent("duration-audio.mp4")
        let captions = root.appendingPathComponent("duration-captions.mkv")
        let sidecar = root.appendingPathComponent("duration-captions.srt")
        let common = ["-nostdin", "-v", "error"]
        _ = try await ToolCommand.run(ffmpeg, common + ["-f", "lavfi", "-i", "testsrc2=size=128x72:rate=25:duration=3",
            "-f", "lavfi", "-i", "sine=frequency=550:duration=3", "-c:v", "libx264", "-threads", "1", "-c:a", "aac", short.path], timeout: 15)
        _ = try await ToolCommand.run(ffmpeg, common + ["-i", short.path, "-f", "lavfi", "-i", "sine=frequency=330:duration=12",
            "-map", "0", "-map", "1:a", "-c:v", "copy", "-c:a", "aac", audio.path], timeout: 15)
        try Data("1\n00:00:09,000 --> 00:00:12,000\nLate caption\n".utf8).write(to: sidecar)
        _ = try await ToolCommand.run(ffmpeg, common + ["-i", short.path, "-i", sidecar.path,
            "-map", "0", "-map", "1:s", "-c", "copy", captions.path], timeout: 15)

        for file in [audio, captions] {
            let store = PlayerStore(libraryURL: root.appendingPathComponent(file.lastPathComponent + ".json"))
            defer { store.shutdown() }
            store.add([file, next])
            try await wait("import differing-duration files") { store.items.count == 2 && store.selectedItem?.info != nil }
            let first = store.items[0], second = store.items[1]
            if file == audio { store.selectAudio(first.info?.audioTracks.first?.index) }
            store.device = UPnP.receiver
            store.preferences.nextEpisode = .immediately
            store.preferences.watchedRule = .atEnd
            UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
            store.play(first.id)
            try await wait("publish the shorter prepared movie") { store.phase == .playing || store.phase == .failed }
            guard let film = store.hosted, store.phase == .playing, let offered = film.windowDuration,
                  (first.info?.duration ?? 0) > 10, (2.8...3.2).contains(offered), store.duration == offered else {
                throw Failure("Playback duration must use the prepared \(file.lastPathComponent) resource. " + store.message)
            }
            UPnP.actual.position = 2
            try await wait("observe the shorter movie playing") { film.playbackConfirmed }
            UPnP.actual.position = offered
            UPnP.actual.state = "STOPPED"
            try await wait("autoplay at the end of the shorter resource") { store.phase == .playing && store.currentID == second.id }
            guard store.item(first.id)?.watched == true, store.item(first.id)?.position == 0 else {
                throw Failure("Shorter prepared movie completion did not advance history")
            }
            store.stopPlayback()
            await store.commandTail?.value
        }
        print("PASS actual prepared duration, watched status and autoplay with selected audio and disabled captions")
    }
}
