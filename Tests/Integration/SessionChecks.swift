import Combine
import Foundation

enum SubtitleRole: String, Codable, Sendable { case forced, hearingImpaired, commentary }
struct MediaTrack {
    var index: Int, language: String, title: String, codec: String
    var isDefault = false
    var subtitleRoles: [SubtitleRole]?
    var label: String { title }
}
struct MediaInfo {
    var container = "MP4"
    var videoCodec = "h264"
    var supportsSamsungCompatibilityCopy: Bool { ["mpeg4", "prores", "wmv3"].contains(videoCodec) }
    var videoCodecName: String { videoCodec == "h264" ? "H.264" : videoCodec.uppercased() }
    var videoDescription: String { videoCodecName }
    var samsungVideoLimitation: String? { videoCodec == "prores" ? "ProRes" : nil }
    var width = 640, height = 480
    var duration: Double = 100
    var audioTracks: [MediaTrack] = []
    var subtitleTracks: [MediaTrack] = []
    func prefersS92CMP4(audioIndex: Int?) -> Bool { container == "AVI" && videoCodec == "mpeg4" }
    func samsungCompatibilityIssue(audioIndex: Int?) -> String? { nil }
    func samsungAudioConversionIndex(audioIndex: Int?) -> Int? {
        audioTracks.first { $0.codec == "dts" && (audioIndex == nil || $0.index == audioIndex) }?.index
    }
}
struct PreparedMedia {
    var url: URL
    let mimeType: String, isRemuxed: Bool
    var mediaInfo = MediaInfo()
    var duration: Double { mediaInfo.duration }
    var scratchDirectory: URL?
    var allowsContainerRetry = true
    var subtitleNotice: String? { nil }
    func cleanup() {
        if let scratchDirectory { try? FileManager.default.removeItem(at: scratchDirectory) }
    }
}
struct ContainerCopyUnavailable: Error {}
enum MediaTools {
    static func fileRevision(_ url: URL) throws -> String {
        var attributes = stat()
        guard stat(url.path, &attributes) == 0 else { throw POSIXError(.ENOENT) }
        return "\(url.path):\(attributes.st_ino):\(attributes.st_size):\(attributes.st_mtimespec):\(attributes.st_ctimespec)"
    }
    @MainActor static var invalidSubtitleChoice: URL?
    @MainActor static var delayedSubtitleChoice: URL?
    @MainActor static var resumeSubtitleCheck: CheckedContinuation<Void, Never>?

    @MainActor static func validateExternalSubtitle(_ url: URL) async throws {
        if url == delayedSubtitleChoice {
            await withCheckedContinuation { resumeSubtitleCheck = $0 }
        }
        if url == invalidSubtitleChoice { throw PlayerStore.PlaybackError("Не удалось определить кодировку субтитров.") }
    }
    struct SubtitleRequest {
        let method: String
        let included: Bool
        let external: URL?
        let index: Int?
    }
    @MainActor static var subtitleRequests: [SubtitleRequest] = []
    @MainActor static var sourceHasSubtitles = false
    @MainActor static var videoCodecByFilename: [String: String] = [:]
    @MainActor static var preparationFailure: Error?
    @MainActor static var remuxFailure: Error?
    @MainActor static var subtitleTracksByFile: [String: [MediaTrack]] = [:]
    @MainActor static var delaySubtitlePreparation = false
    @MainActor static var simulateSubtitleLeak = false
    static let subtitleTrack = MediaTrack(index: 2, language: "eng", title: "English", codec: "subrip")

    @MainActor static func outputInfo(_ info: MediaInfo, method: String, included: Bool, external: URL?, index: Int?) async throws -> MediaInfo {
        subtitleRequests.append(SubtitleRequest(method: method, included: included, external: external, index: index))
        while delaySubtitlePreparation { try await Task.sleep(nanoseconds: 10_000_000) }
        var output = info
        if !included && !simulateSubtitleLeak { output.subtitleTracks = [] }
        if included, let index {
            guard let track = info.subtitleTracks.first(where: { $0.index == index }) else { throw CheckError.failure("unknown subtitle track") }
            output.subtitleTracks = [track]
        }
        if included, external != nil { output.subtitleTracks.append(subtitleTrack) }
        return output
    }
    @MainActor static var probeDuration: Double = 100
    @MainActor static var durationReads: [URL] = []
    @MainActor static var heldDurationURL: URL?
    @MainActor static var failedDurationURL: URL?
    @MainActor static func listDuration(_ url: URL) async throws -> Double {
        durationReads.append(url)
        while heldDurationURL == url { try await Task.sleep(for: .milliseconds(10)) }
        if failedDurationURL == url { throw CheckError.failure("duration unavailable") }
        return probeDuration
    }
    @MainActor static var audioByFilename: [String: [MediaTrack]] = [:]
    @MainActor static var lastPreparedAudio: Int?
    @MainActor static var lastConvertedAudioIndex: Int?
    @MainActor static var samsungCopyCount = 0
    @MainActor static var temporaryCopiesIn: URL?
    static func samsungCompatibilityCopy(_ source: URL, info: MediaInfo, audioIndex: Int?, externalSubtitle: URL?,
                                         includeSubtitles: Bool = false, subtitleIndex: Int? = nil, progress: @escaping @Sendable (Double) -> Void) async throws -> PreparedMedia {
        await MainActor.run { samsungCopyCount += 1 }
        var output = try await outputInfo(info, method: "compatibility", included: includeSubtitles, external: externalSubtitle, index: subtitleIndex)
        output.videoCodec = "h264"
        output.container = "MP4"
        var media = try await preparedSample(source, info: output, createCopy: true, remuxed: false)
        media.allowsContainerRetry = false
        return media
    }
    static func probe(_ url: URL) async throws -> MediaInfo {
        await MainActor.run { MediaInfo(container: url.pathExtension.uppercased(),
                                        videoCodec: videoCodecByFilename[url.lastPathComponent] ?? (url.pathExtension == "avi" ? "mpeg4" : "h264"), duration: probeDuration,
                                        audioTracks: audioByFilename[url.lastPathComponent] ?? [],
                                        subtitleTracks: subtitleTracksByFile[url.lastPathComponent] ?? (sourceHasSubtitles ? [subtitleTrack] : [])) }
    }
    @MainActor static var trackReads = 0
    @MainActor static var failedTrackFile: URL?
    @MainActor static func readTrackLists(_ url: URL) async throws -> (audio: [MediaTrack], subtitles: [MediaTrack]) {
        trackReads += 1
        if failedTrackFile == url { throw CheckError.failure("unreadable tracks") }
        let info = try await probe(url)
        return (info.audioTracks, info.subtitleTracks)
    }
    @MainActor static var delaySlice = false
    @MainActor static var failSlice = false
    @MainActor static func slice(_ prepared: PreparedMedia, at seconds: Double, duration: Double,
                      progress: (@Sendable (Double) -> Void)? = nil) async throws -> (media: PreparedMedia, start: Double) {
        if failSlice { throw CheckError.failure("No space for a temporary seek file") }
        while delaySlice { try await Task.sleep(nanoseconds: 10_000_000) }
        let start = floor(seconds / 2) * 2
        var info = prepared.mediaInfo
        info.duration = duration - start
        return (PreparedMedia(url: prepared.url, mimeType: prepared.mimeType, isRemuxed: true, mediaInfo: info), start)
    }
    static func prepare(_ url: URL, info: MediaInfo, audioIndex: Int?, remux: Bool, externalSubtitle: URL? = nil,
                        includeSubtitles: Bool = false, subtitleIndex: Int? = nil, convertAudioForSamsung: Bool = false,
                        progress: (@Sendable (Double) -> Void)?) async throws -> PreparedMedia {
        await MainActor.run {
            lastPreparedAudio = audioIndex
            lastConvertedAudioIndex = convertAudioForSamsung ? audioIndex : nil
        }
        var output = try await outputInfo(info, method: "prepare", included: includeSubtitles, external: externalSubtitle, index: subtitleIndex)
        if let error = await preparationFailure { throw error }
        if remux, let error = await remuxFailure { throw error }
        if remux { output.container = info.container == "MP4" ? "MKV" : "MP4" }
        let copy = remux || convertAudioForSamsung || (audioIndex != nil && info.audioTracks.count > 1) ||
            (!includeSubtitles && !info.subtitleTracks.isEmpty) || (includeSubtitles && (externalSubtitle != nil || subtitleIndex != nil))
        var media = try await preparedSample(url, info: output, createCopy: copy, remuxed: copy)
        media.allowsContainerRetry = !remux
        return media
    }
    @MainActor private static func preparedSample(_ url: URL, info: MediaInfo, createCopy: Bool, remuxed: Bool) throws -> PreparedMedia {
        if createCopy, let root = temporaryCopiesIn {
            let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let file = dir.appendingPathComponent("test-output.mp4")
            try Data([1, 2, 3]).write(to: file)
            return PreparedMedia(url: file, mimeType: "video/mp4", isRemuxed: remuxed, mediaInfo: info, scratchDirectory: dir)
        }
        return PreparedMedia(url: url, mimeType: "video/mp4", isRemuxed: remuxed, mediaInfo: info)
    }
}
final class FileServer {
    let supportsTimeSeek = false
    private(set) var publishedURL: URL?
    @MainActor static weak var latestPublisher: FileServer?
    @MainActor static var reachable = true
    @MainActor static var lostRoutesRemaining = 0
    @MainActor static var statusAfterPublication: RendererStatus?
    @MainActor static var activeTransfer: URL?
    @MainActor static var keptAliveDuringOutage = false
    @MainActor func hasRecentMediaTransfer(at url: URL, within interval: TimeInterval) -> Bool {
        guard url == publishedURL, url == Self.activeTransfer else { return false }
        if interval == 30 { Self.keptAliveDuringOutage = true }
        return true
    }
    @MainActor func isReachable(at url: URL, from rendererHost: String) async throws -> Bool {
        Self.reachable && publishedURL == url
    }
    @MainActor func publish(file: URL, mimeType: String, rendererHost: String, duration: Double?) async throws -> URL {
        Self.reachable = Self.lostRoutesRemaining == 0
        if !Self.reachable {
            Self.lostRoutesRemaining -= 1
            UPnP.failNextDecoder = true
        }
        Self.latestPublisher = self
        let url = URL(string: "http://127.0.0.1:8181/film/" + UUID().uuidString)!
        publishedURL = url
        if let status = Self.statusAfterPublication {
            Self.statusAfterPublication = nil
            UPnP.actual = status
        }
        return url
    }
    func stop() { publishedURL = nil }
    func revoke() { publishedURL = nil }
}
#if !AUDIT
@main @MainActor struct SessionChecks {
    static func expect(_ condition: @autoclosure () -> Bool, _ text: String) throws {
        guard condition() else { throw CheckError.failure(text) }
    }
    static func until(_ reason: String, seconds: Double = 4, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !condition() && Date() < end { try await Task.sleep(nanoseconds: 40_000_000) }
        try expect(condition(), reason)
    }
    static func checkSubtitleSelection(in root: URL) async throws {
        let store = PlayerStore(libraryURL: root.appendingPathComponent("subtitle-selection.json"))
        defer {
            store.shutdown()
            MediaTools.invalidSubtitleChoice = nil
            MediaTools.delayedSubtitleChoice = nil
            MediaTools.resumeSubtitleCheck?.resume()
            MediaTools.resumeSubtitleCheck = nil
        }
        let movie = root.appendingPathComponent("selection.mp4")
        try Data([0]).write(to: movie)
        store.add([movie])
        try await until("subtitle test episode imported") { store.selection != nil }
        guard let id = store.selection else { throw CheckError.failure("No test episode") }
        let first = root.appendingPathComponent("first.srt")
        let last = root.appendingPathComponent("last.srt")
        let broken = root.appendingPathComponent("broken.srt")
        for url in [first, last, broken] { try Data([0]).write(to: url) }
        MediaTools.invalidSubtitleChoice = broken
        store.setExternalSubtitle(first, for: id)
        try await until("valid SRT attached") { store.item(id)?.externalSubtitle?.url == first }
        store.setExternalSubtitle(broken, for: id)
        try await until("bad SRT explained at selection without playing") { store.subtitleSelectionError?.episode == id }
        try expect(store.item(id)?.externalSubtitle?.url == first && store.phase == .idle, "invalid SRT changed the previous choice")

        MediaTools.delayedSubtitleChoice = broken
        store.setExternalSubtitle(broken, for: id)
        try await until("older validation held") { MediaTools.resumeSubtitleCheck != nil }
        let older = store.subtitleChecks[id]
        store.setExternalSubtitle(last, for: id)
        try await until("new choice attached") { store.item(id)?.externalSubtitle?.url == last }
        MediaTools.resumeSubtitleCheck?.resume()
        MediaTools.resumeSubtitleCheck = nil
        await older?.value
        try expect(store.subtitleSelectionError == nil && store.item(id)?.externalSubtitle?.url == last, "older check overwrote newer choice")

        store.setExternalSubtitle(broken, for: id)
        try await until("validation held while removing episode") { MediaTools.resumeSubtitleCheck != nil }
        let removed = store.subtitleChecks[id]
        store.remove([id])
        MediaTools.resumeSubtitleCheck?.resume()
        MediaTools.resumeSubtitleCheck = nil
        await removed?.value
        try expect(store.item(id) == nil && store.subtitleSelectionError == nil && store.subtitleChecks.isEmpty,
                   "late completion reported an error for a deleted episode")
        print("PASS immediate SRT selection validation, previous choice retained, stale check and deleted row ignored")
    }

    static func checkManualFilesAndPendingTracks(in root: URL) async throws {
        let store = PlayerStore(libraryURL: root.appendingPathComponent("pending-manual.json"))
        let film = root.appendingPathComponent("manual-input.mp4")
        let notes = root.appendingPathComponent("manual-notes.txt")
        let replacement = root.appendingPathComponent("manual-restored.mp4")
        for url in [film, notes, replacement] { try Data([0]).write(to: url) }
        let fileName = film.lastPathComponent
        MediaTools.audioByFilename[fileName] = [
            MediaTrack(index: 1, language: "eng", title: "English", codec: "aac"),
            MediaTrack(index: 2, language: "rus", title: "Russian", codec: "aac")
        ]
        defer {
            store.shutdown()
            MediaTools.audioByFilename[fileName] = nil
            MediaTools.delaySubtitlePreparation = false
        }
        store.add([notes])
        try await until("unsupported manual import explained") { store.imports.isEmpty && !store.message.isEmpty }
        store.add([notes, film, film])
        try await until("mixed manual import finished") { store.imports.isEmpty }
        try expect(store.items.map(\.url) == [film] && store.message.isEmpty, "accept just the video and clear the old import error")
        guard let id = store.selection else { throw CheckError.failure("missing selection") }
        store.selectDevice(UPnP.receiver)
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        let preparations = MediaTools.subtitleRequests.count
        let launches = UPnP.commands.filter { $0.hasPrefix("load ") }.count
        try await until("audio tracks available for the manual import") { store.item(id)?.info?.audioTracks.count == 2 }
        store.selectAudio(1)
        MediaTools.delaySubtitlePreparation = true
        store.play(id)
        try await until("first audio preparation started") {
            MediaTools.subtitleRequests.count == preparations + 1 && MediaTools.lastPreparedAudio == 1
        }
        let ticket = store.generation
        store.play(id)
        store.play(id)
        try expect(store.generation == ticket, "repeat Play during the same preparation is idempotent")
        store.selectAudio(2)
        try await until("preparation uses new audio choice") {
            MediaTools.subtitleRequests.count == preparations + 2 && MediaTools.lastPreparedAudio == 2
        }
        store.play(id)
        MediaTools.delaySubtitlePreparation = false
        try await until("new audio published") { store.phase == .playing }
        try expect(MediaTools.subtitleRequests.count == preparations + 2 && store.selectedAudio == 2 &&
                   UPnP.commands.filter { $0.hasPrefix("load ") }.count == launches + 1,
                   "only the preparation with the new audio reaches the TV")
        let originalURI = store.hosted?.url
        store.relink(id, to: notes)
        try expect(store.item(id)?.url == film && store.hosted?.url == originalURI && !store.message.isEmpty,
                   "choosing a text document for a missing file leaves the active episode alone")
        UPnP.actual.position = 29
        try await until("bookmark before valid relink") { store.position == 29 }
        store.relink(id, to: replacement)
        await store.commandTail?.value
        try expect(store.items.count == 1 && store.item(id)?.url == replacement && store.item(id)?.position == 29 &&
                   store.item(id)?.audioIndex == nil && store.message.isEmpty, "valid relink keeps the episode and bookmark")
        print("PASS mixed manual import, safe relink, duplicate Play, pending audio selection")
    }

    static func checkRecoveryAndSeek(in root: URL) async throws {
        let store = PlayerStore(libraryURL: root.appendingPathComponent("seek-and-recovery.json"))
        defer {
            store.shutdown()
            UPnP.seekClockOffset = 0
            UPnP.refuseSeek = false
            UPnP.addressedReceiver = nil
            UPnP.multicastVisible = true
            MediaTools.delaySlice = false
        }
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        store.add([root.appendingPathComponent("films/S1E1.mp4")])
        try await until("seek fixture imported") { store.items.count == 1 }
        store.selectDevice(UPnP.receiver)
        store.play()
        try await until("seek fixture started") { store.phase == .playing }
        guard let film = store.hosted else { throw CheckError.failure("fixture has no stream") }
        UPnP.seekClockOffset = 3
        store.seek(60)
        try await until("use confirmed receiver clock") { store.position == 63 }
        try expect(store.hosted === film && !film.source.prefersServerSeek, "native seek should keep the original stream")
        UPnP.refuseSeek = true
        MediaTools.delaySlice = true
        store.togglePause()
        try await until("paused before server seek") { store.phase == .paused }
        let commands = UPnP.commands
        store.seek(40)
        try await until("cancellable server seek") { store.canCancelPreparation }
        store.cancelPreparation()
        await store.commandTail?.value
        try expect(store.hosted === film && store.phase == .paused && store.position == 63 && UPnP.commands == commands,
                   "cancel a window copy without changing the URI, playback state or bookmark")
        // Reusing an IP during an outage must not send even one command to its new owner.
        let url = UPnP.endpoint
        let reads = UPnP.addressedChecks
        UPnP.multicastVisible = false
        UPnP.addressedReceiver = RendererDevice(id: "other-tv", name: "Second TV", model: "DMR",
                                                descriptionURL: url, controlURL: url)
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        let ticket = store.invalidate()
        store.startRecovery(film, ticket: ticket)
        try await until("check the replacement TV's identity twice") { UPnP.addressedChecks >= reads + 2 }
        try expect(UPnP.commands == commands && store.phase == .reconnecting, "no commands to replacement TV")
        UPnP.addressedReceiver = UPnP.receiver
        try await until("original TV returned and prepares its bookmark", seconds: 6) { store.canCancelPreparation }
        store.cancelPreparation()
        await store.commandTail?.value
        try expect(store.hosted == nil && store.phase == .paused && store.activeItem?.position == 63,
                   "cancel a bookmark restoration without overwriting the saved position with zero")
        print("PASS receiver identity after DHCP change, confirmed native seek, cancellable window and bookmark restoration")
    }

    static func checkBufferingReports(in root: URL) async throws {
        let fallback = "Не удалось продолжить с сохранённого места."
        let quietError = NSError(domain: "TestError", code: 1,
                                 userInfo: [NSLocalizedDescriptionKey: "unlocalized system detail"])
        try expect(PlayerStore.failureMessage(quietError, fallback: fallback) == fallback, "system details stay out of the UI")
        let reason = "Телевизор не подтвердил перемотку."
        try expect(PlayerStore.failureMessage(PlayerStore.PlaybackError(reason), fallback: fallback) == reason,
                   "a specific failure is shown once, without a competing generic instruction")
        let state = root.appendingPathComponent("buffering-reports.json")
        let store = PlayerStore(libraryURL: state)
        defer {
            store.shutdown()
            FileServer.activeTransfer = nil
            FileServer.reachable = true
            FileServer.statusAfterPublication = nil
            UPnP.online = true
        }
        var storeChanges = 0, clockChanges = 0
        let storeObserver = store.objectWillChange.sink { storeChanges += 1 }
        let clockObserver = store.playbackClock.$position.dropFirst().sink { _ in clockChanges += 1 }
        store.position = 5
        store.position = 5
        try expect(storeChanges == 0 && clockChanges == 1, "ordinary clock updates leave the library untouched")
        storeObserver.cancel()
        clockObserver.cancel()
        store.position = 0
        store.add([root.appendingPathComponent("films/S1E1.mp4")])
        try await until("buffering fixture imported") { store.items.count == 1 }
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        store.selectDevice(UPnP.receiver)
        store.play()
        try await until("fixture playing") { store.phase == .playing }
        guard let film = store.hosted else { throw CheckError.failure("no hosted film") }
        try expect(film.formatDescription == "Формат видео — MP4, H.264.", "format errors name the container and codec")
        let url = film.url
        let commands = UPnP.commands
        FileServer.activeTransfer = url
        UPnP.actual.state = "STOPPED"
        film.idleSince = ProcessInfo.processInfo.systemUptime - 2.2
        try await Task.sleep(nanoseconds: 1_350_000_000)
        try expect(store.hosted === film && UPnP.commands == commands, "fetching the first buffer does not trigger a codec fallback")
        FileServer.activeTransfer = nil
        UPnP.actual.state = "PLAYING"
        UPnP.actual.position = 35
        try await until("confirmed clock before refill") { store.position == 35 }

        UPnP.actual.state = "TRANSITIONING"
        UPnP.actual.position = 0
        try await until("refill indicated") { store.phase == .buffering }
        try expect(store.resumeItem(in: nil)?.position == 35, "zero clock during refill cannot rewind the folder bookmark")
        UPnP.actual.state = "PLAYING"
        UPnP.actual.uri = nil
        // Assert the renderer is still downloading, even though the preferred
        // interface now differs and TrackURI is temporarily unavailable.
        FileServer.activeTransfer = url
        FileServer.reachable = false
        try await Task.sleep(nanoseconds: 8_000_000_000)
        try expect(store.phase == .buffering && store.hosted === film && film.server.publishedURL == url,
                   "a responsive receiver with missing metadata keeps its HTTP stream")
        store.togglePause()
        await store.commandTail?.value
        try expect(store.hosted === film && UPnP.commands == commands,
                   "a missing URI cannot authorize Pause or imply a foreign takeover")
        FileServer.activeTransfer = nil
        FileServer.reachable = true
        UPnP.actual.uri = url
        UPnP.actual.position = 36
        try await until("identified stream continues", seconds: 6) { store.phase == .playing && store.position == 36 }

        FileServer.activeTransfer = url
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        try await until("short idle gap keeps listener") { store.phase == .buffering }
        film.idleSince = ProcessInfo.processInfo.systemUptime - 6
        try await Task.sleep(nanoseconds: 1_150_000_000)
        try expect(film.server.publishedURL == url && store.phase == .buffering,
                   "an active GET outlives the short NO_MEDIA grace without a reload")
        FileServer.activeTransfer = nil
        UPnP.actual = RendererStatus(state: "PLAYING", position: 38, duration: 100, uri: url)
        try await until("short idle gap ends") { store.phase == .playing && store.position == 38 }
        try expect(film.server.publishedURL == url && UPnP.commands == commands, "transient idle never reloads a streaming TV")

        UPnP.online = false
        try await until("network failure before provisional route change") { store.phase == .reconnecting }
        FileServer.reachable = false
        FileServer.statusAfterPublication = RendererStatus(state: "TRANSITIONING", position: 0, duration: 100, uri: nil)
        UPnP.online = true
        try await until("ownership unavailable on final route check", seconds: 8) {
            FileServer.statusAfterPublication == nil && store.phase == .buffering
        }
        try expect(store.hosted === film && film.server.publishedURL == url && UPnP.commands == commands,
                   "staging a replacement listener preserves the old URL until ownership is verified")
        UPnP.actual = RendererStatus(state: "PLAYING", position: 40, duration: 100, uri: url)
        try await until("old URI still usable after provisional route change") { store.phase == .playing && store.position == 40 }
        UPnP.actual.uri = nil
        try await until("buffering while ownership absent") { store.phase == .buffering }
        film.unidentifiedSince = ProcessInfo.processInfo.systemUptime - 121
        FileServer.activeTransfer = url
        try await Task.sleep(nanoseconds: 1_150_000_000)
        try expect(store.hosted === film, "recent video traffic keeps an unidentified session alive beyond its quiet deadline")
        FileServer.activeTransfer = nil
        try await until("inactive unidentified session released", seconds: 5) { store.phase == .awaitingDevice && store.hosted == nil }
        try expect(film.server.publishedURL == nil && UPnP.commands == commands && store.position == 40,
                   "quiet expiry revokes only the local URL and retains confirmed progress")
        UPnP.actual = RendererStatus(state: "STOPPED", position: nil, duration: nil, uri: nil)
        store.play()
        try await until("restarted playback from saved time") { store.phase == .playing && store.position == 40 }
        UPnP.online = false
        try await until("lost control before foreign URI") { store.phase == .reconnecting }
        let beforeForeign = UPnP.commands
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 99, uri: URL(string: "http://127.0.0.1/another-film"))
        UPnP.online = true
        try await until("explicit foreign URI releases even when stopped", seconds: 6) { store.hosted == nil && store.phase == .awaitingDevice }
        try expect(UPnP.commands == beforeForeign, "recovery cannot replace or stop a different movie")

        UPnP.actual = RendererStatus(state: "STOPPED", position: nil, duration: nil, uri: nil)
        store.play()
        try await until("buffering-stop fixture playing") { store.phase == .playing && store.position == 40 }
        UPnP.actual.position = 0
        store.stopPlayback()
        await store.commandTail?.value
        try expect(store.resumeItem(in: nil)?.position == 40, "PLAYING zero on final status cannot wipe the bookmark")
        store.play()
        try await until("bookmark retained after stop") { store.phase == .playing && store.position == 40 }
        store.seek(0)
        try await until("explicit zero seek confirmed") { store.resumeItem(in: nil)?.position == 0 && store.position == 0 }
        store.stopPlayback()
        await store.commandTail?.value
        try expect(store.resumeItem(in: nil)?.position == 0, "explicitly seeking to the beginning survives Stop")
        print("PASS clock isolation, startup and refill, bounded quiet expiry, route changes, foreign URI and explicit zero seek")
    }

    static func checkDamagedHierarchy(in root: URL) throws {
        let a = UUID(), b = UUID(), orphan = UUID(), unknown = UUID(), episode = UUID()
        func folder(_ id: UUID, _ parent: UUID?) -> [String: String] {
            var record = ["id": id.uuidString, "name": id.uuidString]
            record["parentID"] = parent?.uuidString
            return record
        }
        let state = root.appendingPathComponent("damaged-folders.json")
        let manifest: [String: Any] = [
            "revision": UUID().uuidString, "autoNext": true, "selectedFolderID": orphan.uuidString,
            "folders": [folder(a, b), folder(b, a), folder(a, nil), folder(orphan, unknown), folder(PlayerStore.rootQueue, nil)],
            "items": [["id": episode.uuidString, "url": root.appendingPathComponent("films/S1E1.mp4").absoluteString,
                       "position": 16, "folderID": orphan.uuidString]]
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: state)
        let store = PlayerStore(libraryURL: state)
        try expect(store.folders.map(\.id) == [a, b, orphan] && store.folders.filter { $0.parentID == nil }.count == 2,
                   "duplicate IDs, reserved root, orphan and cycle repaired")
        try expect(store.selectedFolder?.id == orphan && store.selectedFolder?.parentID == nil &&
                   store.selectedItem?.id == episode && store.selectedItem?.position == 16, "repair retains episode and progress")
        store.shutdown()
        let repaired = try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any]
        try expect((repaired?["folders"] as? [[String: Any]])?.count == 3, "repaired hierarchy persisted")
        print("PASS invalid saved folder hierarchy recovered without losing episode position")
    }

    static func checkSamsungFallback(in root: URL) async throws {
        let dts = root.appendingPathComponent("DTS-only.mkv")
        try Data([1]).write(to: dts)
        MediaTools.audioByFilename[dts.lastPathComponent] = [MediaTrack(index: 2, language: "pol", title: "Original", codec: "dts")]
        defer { MediaTools.audioByFilename.removeValue(forKey: dts.lastPathComponent) }
        for mode in ["automatic", "original"] {
            let store = PlayerStore(libraryURL: root.appendingPathComponent("dts-" + mode + ".json"))
            MediaTools.temporaryCopiesIn = root
            defer { store.shutdown(); MediaTools.temporaryCopiesIn = nil }
            store.add([dts])
            try await until("DTS fixture imported") { store.items.count == 1 }
            store.selectDevice(UPnP.receiver)
            guard let id = store.selectedItem?.id, let index = store.index(id) else { throw CheckError.failure("Missing DTS fixture") }
            store[index].position = 12
            UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
            if mode == "original" { store.playOriginal(id) } else { store.play(id) }
            try await until("DTS fixture playing") { store.phase == .playing && store.loadingRequest == nil }
            try expect(MediaTools.lastConvertedAudioIndex == (mode == "original" ? nil : 2) && UPnP.actual.position == 12,
                       "Audio conversion follows the viewing mode and preserves the bookmark")
            if mode == "automatic" {
                let prepared = store.hosted?.prepared.url
                store.stopPlayback()
                await store.commandTail?.value
                store.selectAudio(2)
                let requests = MediaTools.subtitleRequests.count
                store.play(id)
                try await until("explicit selection of the same prepared dub") { store.phase == .playing && store.loadingRequest == nil }
                try expect(prepared != nil && prepared != dts && store.hosted?.prepared.url == prepared
                           && MediaTools.subtitleRequests.count == requests, "automatic and explicit selection reuse the same converted dub")
            }
        }
        let file = root.appendingPathComponent("Xvid.avi")
        try Data([1]).write(to: file)
        for failure in ["load", "decoder", "original", "reject-both"] {
            // Even original mode may repackage a video to honor disabled subtitles.
            // A rejected repackaged original must still bypass the H.264 fallback.
            MediaTools.sourceHasSubtitles = failure == "original"
            defer { MediaTools.sourceHasSubtitles = false }
            let store = PlayerStore(libraryURL: root.appendingPathComponent("compat-" + failure + ".json"))
            store.add([file])
            try await until("Xvid import") { store.items.count == 1 }
            store.selectDevice(UPnP.receiver)
            guard let id = store.selectedItem?.id, let index = store.index(id) else { throw CheckError.failure("missing Xvid") }
            store[index].position = 27
            UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
            UPnP.rejectLoads = failure == "decoder" ? 0 : (failure == "reject-both" ? 2 : 1)
            UPnP.failNextDecoder = failure == "decoder"
            let originalCount = MediaTools.samsungCopyCount
            if failure == "original" { store.playOriginal(id) } else { store.play(id) }
            if failure == "original" || failure == "reject-both" {
                try await until("stop after confirmed rejection of " + failure) { store.phase == .failed && store.loadingRequest == nil }
                try expect(MediaTools.samsungCopyCount - originalCount == (failure == "original" ? 0 : 1),
                           "original must bypass re-encoding; fallback must not retry itself")
            } else {
                try await until("compatible stream resumes after " + failure, seconds: 9) {
                    store.hosted?.isSamsungCompatibilityCopy == true && store.phase == .playing && UPnP.actual.position == 27
                }
                try expect(MediaTools.samsungCopyCount == originalCount + 1, "single H.264 retry")
            }
            store.shutdown()
        }
        print("PASS Samsung Xvid fallback after container or decoder rejection, bookmark retained and original respected")
        try await checkRejectedFormatWithBookmark(in: root)
        try await checkCompatibleVideoRetries(in: root)
    }

    static func checkRejectedFormatWithBookmark(in root: URL) async throws {
        let cases: [(name: String, filtered: Bool, setup: () -> Void, container: String?, loads: Int, preparations: Int)] = [
            ("Accepted.mp4", false, {}, "MP4", 1, 1),
            ("Direct.mp4", false, { UPnP.failNextDecoder = true }, "MKV", 2, 2),
            ("Filtered.mkv", true, { UPnP.nextLoadError = RendererError.soap(716, "Resource rejected") }, "MP4", 2, 2),
            ("Play-rejected.mp4", false, { UPnP.nextPlayError = RendererError.soap(714, "Format not supported") }, "MKV", 2, 2),
            ("Play-rejected-704.mp4", false, { UPnP.nextPlayError = RendererError.soap(704, "Format not supported for playback") }, "MKV", 2, 2),
            ("Disconnected.mp4", false, { UPnP.nextLoadError = URLError(.networkConnectionLost) }, nil, 1, 1),
            ("Route-changed.mp4", false, { FileServer.lostRoutesRemaining = 1 }, "MP4", 2, 1),
            ("Unreachable.mp4", false, { FileServer.lostRoutesRemaining = 2 }, nil, 2, 1)
        ]
        for fixture in cases {
            let name = fixture.name
            let file = root.appendingPathComponent(name)
            try Data([1]).write(to: file)
            let store = PlayerStore(libraryURL: root.appendingPathComponent(name + "-rejected.json"))
            MediaTools.sourceHasSubtitles = fixture.filtered
            defer { store.shutdown(); MediaTools.sourceHasSubtitles = false }
            store.add([file])
            try await until("import format retry fixture") { store.selectedItem != nil }
            guard let id = store.selection, let index = store.index(id) else { throw CheckError.failure("missing retry fixture") }
            store[index].position = 27
            store.device = UPnP.receiver
            UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
            fixture.setup()
            let commands = UPnP.commands.count
            let preparations = MediaTools.subtitleRequests.count
            let encodes = MediaTools.samsungCopyCount
            store.play(id)
            try await until("format retry completed") {
                store.loadingRequest == nil && (store.phase == .playing || store.phase == .failed || store.phase == .awaitingDevice)
            }
            if let container = fixture.container {
                try expect(store.phase == .playing && UPnP.actual.position == 27 && store.hosted?.prepared.mediaInfo.container == container,
                           name + " resumes in the expected container")
            } else {
                try expect(store.hosted == nil && (store.phase == .failed || (store.phase == .awaitingDevice && store.device == nil)),
                           name + " releases the failed stream")
            }
            let loads = UPnP.commands.dropFirst(commands).filter { $0.hasPrefix("load ") }
            try expect(store.confirmedPosition == 27 && store.item(id)?.position == 27 && loads.count == fixture.loads
                       && MediaTools.subtitleRequests.count == preparations + fixture.preparations && MediaTools.samsungCopyCount == encodes,
                       name + " retains the bookmark and performs only the necessary preparations")
        }
        print("PASS direct playback, alternate container after Load, Play or decoder errors, reuse after a route change, saved bookmarks and no format retry on network errors")
    }

    static func checkCompatibleVideoRetries(in root: URL) async throws {
        let cases: [(name: String, codec: String, rejections: Int, remuxFailure: Error?, success: Bool, loads: Int, encodes: Int)] = [
            ("Editing.mov", "prores", 0, nil, true, 1, 1),
            ("Archive.wmv", "wmv3", 2, nil, true, 3, 1),
            ("Unmuxable.wmv", "wmv3", 1, ContainerCopyUnavailable(), true, 2, 1),
            ("NoSpace.wmv", "wmv3", 1, CocoaError(.fileWriteOutOfSpace), false, 1, 0),
            ("Rejected.wmv", "wmv3", 3, nil, false, 3, 1)
        ]
        for fixture in cases {
            let file = root.appendingPathComponent(fixture.name)
            let store = PlayerStore(libraryURL: root.appendingPathComponent(fixture.name + ".json"))
            MediaTools.videoCodecByFilename[fixture.name] = fixture.codec
            MediaTools.remuxFailure = fixture.remuxFailure
            defer {
                store.shutdown()
                MediaTools.videoCodecByFilename.removeValue(forKey: fixture.name)
                MediaTools.remuxFailure = nil
                UPnP.rejectLoads = 0
            }
            try Data([1]).write(to: file)
            store.add([file])
            try await until("import " + fixture.name) { store.selection != nil }
            guard let id = store.selection, let index = store.index(id) else { throw CheckError.failure("missing fixture") }
            store[index].position = 27
            store.device = UPnP.receiver
            UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
            UPnP.rejectLoads = fixture.rejections
            let start = UPnP.commands.count, encodes = MediaTools.samsungCopyCount
            store.play(id)
            try await until("finish " + fixture.name) {
                store.loadingRequest == nil && (store.phase == .playing || store.phase == .failed)
            }
            try expect((store.phase == .playing) == fixture.success && store.item(id)?.position == 27, fixture.name + " result and bookmark")
            if fixture.success {
                try expect(store.hosted?.isSamsungCompatibilityCopy == true && UPnP.actual.position == 27, fixture.name + " compatible playback")
            } else {
                try expect(!store.message.isEmpty && !store.canCancelPreparation, fixture.name + " finished failure without an active preparation")
            }
            let loads = UPnP.commands.dropFirst(start).filter { $0.hasPrefix("load ") }.count
            try expect(loads == fixture.loads && MediaTools.samsungCopyCount - encodes == fixture.encodes,
                       fixture.name + " expected \(fixture.loads) loads and \(fixture.encodes) encodes, received \(loads) and \(MediaTools.samsungCopyCount - encodes)")
        }
        print("PASS bounded Samsung format retries for ProRes, legacy video, incompatible muxer, low disk space and permanent rejection")
    }

    static func checkFirstFrameResume(in root: URL) async throws {
        let watched = UUID(), candidate = UUID(), state = root.appendingPathComponent("first-frame-resume.json")
        let manifest: [String: Any] = [
            "items": [["id": watched.uuidString, "url": root.appendingPathComponent("films/S1E1.mp4").absoluteString, "position": 32],
                      ["id": candidate.uuidString, "url": root.appendingPathComponent("films/S1E2.mp4").absoluteString, "position": 0]],
            "selection": watched.uuidString, "autoNext": false
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: state)
        let store = PlayerStore(libraryURL: state)
        defer { store.shutdown() }
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        store.selectDevice(UPnP.receiver)
        store.playOriginal(candidate)
        try await until("unverified first frame") { store.phase == .playing && store.currentID == candidate }
        try expect(UPnP.actual.position == 0 && store.resumeItem(in: nil)?.id == watched,
                   "accepting Play at zero does not displace the last watched episode")
        UPnP.actual.playbackError = true
        try await until("decoder rejects first frame") { store.phase == .failed }
        try expect(store.resumeItem(in: nil)?.id == watched && store.resumeItem(in: nil)?.position == 32,
                   "decoder failure at zero keeps the original folder bookmark")
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        store.playOriginal(candidate)
        try await until("candidate restarts") { store.phase == .playing }
        UPnP.actual.position = 2
        try await until("confirmed playback replaces bookmark") {
            store.resumeItem(in: nil)?.id == candidate && store.resumeItem(in: nil)?.position == 2
        }
        print("PASS decoder rejection at first frame preserves previous episode and time")
    }

    static func checkMissingResume(in root: URL) async throws {
        let id = UUID(), state = root.appendingPathComponent("missing-resume.json")
        let missing = root.appendingPathComponent("missing-episode.mp4")
        let manifest: [String: Any] = ["items": [["id": id.uuidString, "url": missing.absoluteString, "position": 35]],
                                       "selection": id.uuidString, "autoNext": false]
        try JSONSerialization.data(withJSONObject: manifest).write(to: state)
        let store = PlayerStore(libraryURL: state)
        defer { store.shutdown() }
        UPnP.actual = RendererStatus(state: "PLAYING", position: 5, duration: 60, uri: URL(string: "http://127.0.0.1/foreign"))
        store.selectDevice(UPnP.receiver)
        let commands = UPnP.commands
        store.resumePlayback(in: nil)
        try await until("missing local source explained") { store.phase == .failed && store.message.contains("недоступен") }
        try expect(!store.requiresTakeover && UPnP.commands == commands && store.resumeItem(in: nil)?.position == 35,
                   "missing episode keeps its bookmark without interrupting the television")
    }

    static func checkTakeoverReuse(in root: URL) async throws {
        let store = PlayerStore(libraryURL: root.appendingPathComponent("prepared-question.json"))
        defer { store.shutdown() }
        let movie = root.appendingPathComponent("takeover-film.mp4")
        try Data([1]).write(to: movie)
        store.add([movie])
        try await until("takeover fixture loaded") { store.selectedItem?.info != nil }
        store.selectDevice(UPnP.receiver)
        defer { MediaTools.delaySubtitlePreparation = false }
        let foreign = URL(string: "http://127.0.0.1/foreign-A")!
        let different = URL(string: "http://127.0.0.1/foreign-B")!
        func prepareUntilBusy() async throws {
            UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
            let before = MediaTools.subtitleRequests.count
            MediaTools.delaySubtitlePreparation = true
            store.playRemuxed(store.selection)
            try await until("remux started before TV changed") {
                store.canCancelPreparation && MediaTools.subtitleRequests.count > before
            }
            UPnP.actual = RendererStatus(state: "PLAYING", position: 0, duration: 100, uri: foreign)
            MediaTools.delaySubtitlePreparation = false
            try await until("prepared title awaits consent") { store.requiresTakeover }
            try expect(FileServer.latestPublisher != nil && FileServer.latestPublisher?.publishedURL == nil,
                       "retain the prepared copy without a listening server")
        }
        let calls = MediaTools.subtitleRequests.count
        let commands = UPnP.commands.count
        try await prepareUntilBusy()
        UPnP.actual.uri = different
        store.confirmTakeover(true)
        try await until("different TV stream requires fresh consent") { store.requiresTakeover }
        try expect(UPnP.commands.count == commands, "consent for a previous stream cannot stop the new one")
        store.confirmTakeover(true)
        try await until("consented title plays") { store.phase == .playing }
        try expect(MediaTools.subtitleRequests.count == calls + 1, "two ownership checks reuse the same remux")
        store.stopPlayback()
        try await until("old test stream stopped") { UPnP.actual.state == "STOPPED" }
        try await prepareUntilBusy()
        store.confirmTakeover(false)
        try expect(FileServer.latestPublisher == nil, "dismissing the prompt releases the prepared media owner immediately")
        try await prepareUntilBusy()
        try Data([2, 3]).write(to: movie)
        store.confirmTakeover(true)
        try await until("replaced file starts playing") { store.phase == .playing }
        try expect(MediaTools.subtitleRequests.count == calls + 4, "replaced input gets a new remux")
        store.stopPlayback()
        try await until("second stream stopped") { UPnP.actual.state == "STOPPED" }
        try await prepareUntilBusy()
        store.setSubtitlesEnabled(true, for: store.selection!)
        store.confirmTakeover(true)
        try await until("current subtitle choice applied after consent") { store.phase == .playing }
        try expect(store.hosted?.source.subtitlesEnabled == true, "user changes during the prompt invalidate prepared settings")
        store.stopPlayback()
        try await until("last test stream stopped") { UPnP.actual.state == "STOPPED" }
        print("PASS prepared takeover reuse, cleanup, receiver ownership and changed source/settings")
    }

    static func checkVisibleRowsAndDeletion(in root: URL) async throws {
        let store = PlayerStore(libraryURL: root.appendingPathComponent("queue-neighbours.json"))
        MediaTools.durationReads = []
        defer {
            MediaTools.heldDurationURL = nil
            MediaTools.failedDurationURL = nil
            MediaTools.durationReads = []
            store.shutdown()
        }
        let urls = (1...20).map { root.appendingPathComponent(String(format: "viewport-%02d.mp4", $0)) }
        for url in urls { try Data([0]).write(to: url) }
        store.add(urls)
        try await until("viewport test imported") { store.items.count == 20 && store.selectedItem?.info != nil }
        let ids = store.items.map(\.id)
        store.setMetadataViewport(Array(ids[1..<9]), in: nil)
        store.setMetadataViewport(Array(ids[12..<20]), in: nil)
        store.phase = .preparing
        store.selection = ids[19]
        try await until("selected row receives full tracks while preparing") { store.item(ids[19])?.info != nil }
        try await Task.sleep(for: .milliseconds(200))
        try expect(MediaTools.durationReads.isEmpty, "preparation defers neighbouring rows after scrolling settles")
        store.phase = .buffering
        try await Task.sleep(for: .milliseconds(180))
        try expect(MediaTools.durationReads.isEmpty, "buffering preserves priority for playback")

        let firstNeighbour = store.items[12].url
        MediaTools.heldDurationURL = firstNeighbour
        store.phase = .playing
        try await until("neighbouring duration read begins") { MediaTools.durationReads.contains(firstNeighbour) }
        store.selection = ids[12]
        try await until("selecting a pending duration starts its full probe immediately") { store.item(ids[12])?.info != nil }
        MediaTools.heldDurationURL = nil
        try await until("visible rows receive durations without loading their tracks") {
            store.items[13..<19].allSatisfy { $0.listDuration == MediaTools.probeDuration && $0.info == nil }
        }
        try expect(store.items[1..<12].allSatisfy { $0.info == nil && $0.listDuration == nil } &&
                   Set(MediaTools.durationReads).isDisjoint(with: store.items[1..<12].map(\.url)),
                   "intermediate scroll positions never trigger probes")
        let readCount = MediaTools.durationReads.count
        store.selection = ids[14]
        try await until("selecting a measured row loads full tracks") { store.item(ids[14])?.info != nil }
        try expect(MediaTools.durationReads.count == readCount, "moving the selection does not rescan measured neighbours")
        let unreadable = store.items[1].url
        MediaTools.failedDurationURL = unreadable
        store.setMetadataViewport([ids[1]], in: nil)
        try await until("failed background duration attempted") { MediaTools.durationReads.contains(unreadable) }
        store.setMetadataViewport([ids[1], ids[2]], in: nil)
        try await until("other visible duration survives a failure") { store.item(ids[2])?.listDuration != nil }
        try expect(MediaTools.durationReads.filter { $0 == unreadable }.count == 1, "a row with a failed duration is not repeatedly scanned")
        store.selection = ids[1]
        try await until("failed lightweight read does not block full metadata on explicit selection") { store.selectedItem?.info != nil }
        let readsBeforeDisconnect = MediaTools.durationReads.count
        store.unavailableFolders.insert(store.displayedQueue)
        store.setMetadataViewport([ids[4]], in: nil)
        try await Task.sleep(for: .milliseconds(200))
        try expect(MediaTools.durationReads.count == readsBeforeDisconnect,
                   "visible rows in an unavailable folder start no probes")
        store.unavailableFolders.remove(store.displayedQueue)
        try await until("reconnected folder resumes the same viewport without reopening it") {
            store.item(ids[4])?.listDuration == MediaTools.probeDuration && store.item(ids[4])?.info == nil
        }
        store.selection = ids[8]
        store.resumeItems[store.displayedQueue] = ids[4]
        store.remove([ids[7], ids[8], ids[9]])
        try expect(store.selection == ids[10] && store.resumeItem(in: nil)?.id == ids[4], "use next surviving row independently of resume")
        store.remove([ids[12]])
        try expect(store.selection == ids[10], "deleting a different row preserves the selection")
        store.selection = ids[19]
        store.remove([ids[18], ids[19]])
        try expect(store.selection == ids[17], "removing the end selects the closest preceding row")
        store.remove(Set(store.items.map(\.id)))
        try expect(store.selection == nil, "empty queue clears selection")
        print("PASS duration-only visible rows, immediate full metadata on selection, deferred background reads and adjacent deletion selection")
    }

    static func checkLibraryWork(in root: URL) async throws {
        let state = root.appendingPathComponent("on-demand.json")
        let store = PlayerStore(libraryURL: state)
        store.setDevicePickerVisible(true)
        try expect(store.discovering, "opening the device picker starts discovery")
        store.setDevicePickerVisible(false)
        try expect(!store.discovering, "closing the picker cancels its in-flight search")
        store.setDevicePickerVisible(true)
        store.refreshDevices()
        store.setDevicePickerVisible(false)
        try expect(store.discovering, "explicit refresh survives picker dismissal")
        try await until("quick reopen receives devices") { !store.discovering && !store.devices.isEmpty }

        let folder = store.createFolder(named: "Import destination")!
        store.selectFolder(nil)
        store.add([root.appendingPathComponent("films")], in: folder)
        try await until("targeted import finishes") { store.queues[folder]?.count == 3 }
        try expect(store.items.isEmpty && store.queues[folder]?.allSatisfy({ $0.info == nil }) == true,
                   "hidden import keeps its intended folder without scanning metadata")
        store.selectFolder(folder)
        try await until("selected episode receives metadata") { store.selectedItem?.info != nil }
        try expect(store.items.dropFirst().allSatisfy { $0.info == nil }, "unseen episodes incur no probes")
        store.setMetadataViewport([store.items[1].id], in: folder)
        try await until("visible neighbour gets only its duration") {
            store.items[1].listDuration == MediaTools.probeDuration && store.items[1].info == nil
        }
        store.selectDevice(UPnP.receiver)
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        store.play()
        try await until("episode playing") { store.phase == .playing }
        UPnP.actual.position = 16
        try await until("confirmed timestamp before stop") { store.position == 16 }
        store.stopPlayback()
        try await until("owned playback stopped") { UPnP.actual.state == "STOPPED" }
        try expect(!store.canStopPlayback && store.hosted == nil && store.currentID == nil &&
                   store.selectedItem?.position == 16, "stop tears down hosting and retains progress")
        UPnP.delayNextLoad = true
        store.play()
        try await until("resume after transient Play rejection and late TrackURI", seconds: 8) {
            store.phase == .playing && UPnP.actual.position == 16
        }
        UPnP.actual.uri = URL(string: "http://127.0.0.1/other-source")
        let count = UPnP.commands.count
        store.stopPlayback()
        await store.commandTail?.value
        try expect(UPnP.commands.count == count, "stopping after foreign takeover leaves the television alone")
        store.shutdown()

        let saved = try Data(contentsOf: state)
        let restored = PlayerStore(libraryURL: state)
        try await until("remembered receiver restored") { restored.device?.id == UPnP.receiver.id }
        restored.shutdown()
        let reopened = try Data(contentsOf: state)
        try expect(saved == reopened, "opening and closing an unchanged library does not rewrite its manifest")
        print("PASS scoped discovery, remembered receiver, import destination, on-demand metadata, ownership-safe stop and unchanged manifest")
    }

    static func checkAddressedReceiverRestore(in root: URL) async throws {
        let state = root.appendingPathComponent("manual-receiver.json")
        let original = PlayerStore(libraryURL: state)
        original.selectDevice(try await original.addDevice(at: UPnP.endpoint))
        original.shutdown()
        UPnP.multicastVisible = false
        defer { UPnP.multicastVisible = true; UPnP.addressedReceiver = nil; UPnP.holdDiscoveryOpen = false }
        UPnP.holdDiscoveryOpen = true
        let restored = PlayerStore(libraryURL: state)
        try await until("saved UDN becomes available before multicast ends") { restored.device?.id == UPnP.receiver.id }
        try expect(restored.discovering && restored.devices.contains(UPnP.receiver), "picker can select the verified receiver immediately")
        UPnP.holdDiscoveryOpen = false
        try await until("manual receiver restore without multicast") { !restored.discovering }
        try expect(restored.device?.id == UPnP.receiver.id, "remembered address must restore verified receiver")
        restored.shutdown()
        UPnP.addressedReceiver = RendererDevice(id: "different-device", name: "Other", model: "DMR",
                                               descriptionURL: UPnP.endpoint, controlURL: UPnP.endpoint)
        let changed = PlayerStore(libraryURL: state)
        try await until("revalidation of remembered address") { !changed.discovering }
        try expect(changed.device == nil && changed.devices.isEmpty, "ignore a different device now using that IP")
        changed.shutdown()
        print("PASS manual receiver restored without multicast; reassigned IP cannot select a different device")
    }

    static func checkSubtitlePolicy(in root: URL) async throws {
        let first = UUID(), second = UUID()
        let state = root.appendingPathComponent("subtitle-policy.json")
        let firstURL = root.appendingPathComponent("films/S1E1.mp4")
        let secondURL = root.appendingPathComponent("films/S1E2.mp4")
        let thirdURL = root.appendingPathComponent("films/S1E10.mp4")
        let srt = root.appendingPathComponent("episode.srt")
        try Data("1\n00:00:00,000 --> 00:00:01,000\nTest\n".utf8).write(to: srt)
        let manifest: [String: Any] = [
            "items": [["id": first.uuidString, "url": firstURL.absoluteString, "position": 26],
                      ["id": second.uuidString, "url": secondURL.absoluteString, "position": 0, "subtitlesEnabled": true],
                      ["id": UUID().uuidString, "url": thirdURL.absoluteString, "position": 0, "subtitlesEnabled": false]],
            "selection": first.uuidString, "autoNext": false
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: state)
        MediaTools.sourceHasSubtitles = true
        MediaTools.subtitleRequests.removeAll()
        defer {
            MediaTools.sourceHasSubtitles = false
            MediaTools.delaySubtitlePreparation = false
            MediaTools.simulateSubtitleLeak = false
            UPnP.refuseSeek = false
            UPnP.online = true
        }
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        let store = PlayerStore(libraryURL: state)
        defer { store.shutdown() }
        try expect(store.items.map(\.subtitlesEnabled) == [false, true, false],
                   "legacy records use off for an absent preference and preserve explicit on or off")
        store.setExternalSubtitle(srt, for: first)
        try await until("SRT validation finished") { store.item(first)?.externalSubtitle?.url == srt }
        store.selectDevice(UPnP.receiver)
        store.play(first)
        try await until("first playback follows new subtitle default") { store.phase == .playing }
        try expect(store.hosted?.prepared.isRemuxed == true && store.delivery.isEmpty,
                   "removing subtitle tracks does not label an ordinary stream as a compatible copy")
        try expect(store.hosted?.prepared.mediaInfo.subtitleTracks.isEmpty == true &&
                   MediaTools.subtitleRequests.last?.included == false && MediaTools.subtitleRequests.last?.external == nil,
                   "attaching SRT while off does not enable embedded or external subtitles")
        store.setSubtitlesEnabled(true, for: first)
        try await until("explicitly enabled embedded and external subtitles playing") {
            store.phase == .playing && store.hosted?.prepared.mediaInfo.subtitleTracks.count == 2
        }
        store.setSubtitlesEnabled(false, for: first)
        try await until("live stream updated without subtitles") {
            store.phase == .playing && store.hosted?.source.subtitlesEnabled == false
        }
        try expect(store.hosted?.prepared.mediaInfo.subtitleTracks.isEmpty == true && UPnP.actual.position == 26 &&
                   store.resumeItem(in: nil)?.id == first && store.selectedItem?.externalSubtitle?.url == srt &&
                   MediaTools.subtitleRequests.last?.external == nil, "live switch preserves progress and stored attachment")
        UPnP.refuseSeek = true
        store.seek(46)
        try await until("seek window preserves filtered program") { store.phase == .playing && store.position == 46 }
        try expect(store.hosted?.source.subtitlesEnabled == false && store.hosted?.prepared.mediaInfo.subtitleTracks.isEmpty == true,
                   "server seek cannot reintroduce removed tracks")
        UPnP.refuseSeek = false
        UPnP.online = false
        try await until("muted stream offline") { store.phase == .reconnecting }
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        UPnP.online = true
        try await until("muted stream reconnected", seconds: 8) { store.phase == .playing && store.position == 46 }
        try expect(store.hosted?.prepared.mediaInfo.subtitleTracks.isEmpty == true, "recovery republishes the filtered file")

        store.togglePause()
        try await until("paused before restoring subtitles") { store.phase == .paused }
        store.setSubtitlesEnabled(true, for: first)
        try await until("paused stream restored embedded and attached subtitles") {
            store.phase == .paused && store.hosted?.prepared.mediaInfo.subtitleTracks.count == 2
        }
        try expect(UPnP.actual.state == "PAUSED_PLAYBACK" && store.position == 46 && store.items[1].subtitlesEnabled,
                   "pause, time and the other episode remain independent")

        let beforeCancel = UPnP.commands.count
        MediaTools.delaySubtitlePreparation = true
        store.setSubtitlesEnabled(false, for: first)
        try await until("subtitle preparation cancellable") { store.canCancelPreparation }
        try expect(store.message == "Подготовка…", "normal preparation does not show subtitle operations")
        store.setSubtitlesEnabled(true, for: first)
        try expect(store.phase == .paused && !store.canCancelPreparation && UPnP.commands.count == beforeCancel,
                   "reversing a pending subtitle-only switch keeps the original URI")
        store.setSubtitlesEnabled(false, for: first)
        try await until("second subtitle preparation cancellable") { store.canCancelPreparation }
        store.cancelPreparation()
        MediaTools.delaySubtitlePreparation = false
        try expect(store.phase == .paused && store.items[0].subtitlesEnabled && UPnP.commands.count == beforeCancel,
                   "cancel keeps original URI and restores the active policy")
        MediaTools.simulateSubtitleLeak = true
        store.setSubtitlesEnabled(false, for: first)
        try await until("malformed filtered output rejected") { store.items[0].subtitlesEnabled && store.message.contains("субтитров") }
        MediaTools.simulateSubtitleLeak = false
        try expect(UPnP.commands.count == beforeCancel, "a preparation error cannot send an unfiltered fallback")
        try await until("old paused program remains active") { store.phase == .paused }

        MediaTools.delaySubtitlePreparation = true
        store.setSubtitlesEnabled(false, for: first)
        try await until("preparing before external takeover") { store.canCancelPreparation }
        UPnP.actual = RendererStatus(state: "PLAYING", position: 5, duration: 50, uri: URL(string: "http://127.0.0.1/foreign"))
        MediaTools.delaySubtitlePreparation = false
        try await until("consent required after another film starts") { store.requiresTakeover }
        store.confirmTakeover(false)
        try await until("foreign session left alone") { store.hosted == nil }
        try expect(UPnP.commands.count == beforeCancel, "declined change sends no commands to foreign content")

        store.setSubtitlesEnabled(false, for: first)
        store.selection = second
        store.shutdown()
        let restored = PlayerStore(libraryURL: state)
        defer { restored.shutdown() }
        try expect(restored.items.map(\.subtitlesEnabled) == [false, true, false] &&
                   restored.items[0].externalSubtitle?.url.lastPathComponent == srt.lastPathComponent,
                   "per-episode preference and attached SRT survive relaunch")
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        restored.selectDevice(UPnP.receiver)
        restored.playOriginal(first)
        try await until("explicit original respects muted subtitles") {
            restored.phase == .playing && restored.hosted?.source.forcedOriginal == true
        }
        try expect(restored.hosted?.prepared.mediaInfo.subtitleTracks.isEmpty == true && MediaTools.subtitleRequests.last?.external == nil,
                   "explicit original retains the forced-off policy")
        restored.setSubtitlesEnabled(true, for: first)
        try await until("original session re-enables embedded tracks") {
            restored.phase == .playing && restored.hosted?.source.subtitlesEnabled == true
        }
        try expect(restored.hosted?.prepared.mediaInfo.subtitleTracks.count == 1 && MediaTools.subtitleRequests.last?.external == nil &&
                   restored.position == 46, "changing original mode retains its audio/video and attachment policy")

        restored.selection = second
        restored.setSubtitlesEnabled(false, for: second)
        restored.play(second)
        try await until("muted video playing") { restored.currentID == second && restored.phase == .playing }
        try expect(MediaTools.subtitleRequests.last?.method == "prepare" && MediaTools.subtitleRequests.last?.included == false &&
                   restored.hosted?.prepared.mediaInfo.subtitleTracks.isEmpty == true, "automatic playback carries subtitle preference")
        let legacy = root.appendingPathComponent("captioned-legacy.avi")
        try Data([1]).write(to: legacy)
        restored.add([legacy])
        try await until("legacy source imported") { restored.items.count == 4 }
        let avi = restored.items[3].id
        try expect(!restored.items[3].subtitlesEnabled, "a newly imported file defaults to subtitles off")
        UPnP.rejectLoads = 1
        restored.play(avi)
        try await until("Samsung fallback keeps subtitles off") {
            restored.currentID == avi && restored.phase == .playing && restored.hosted?.isSamsungCompatibilityCopy == true
        }
        try expect(restored.delivery == "Совместимый формат", "only the Samsung transcode advertises compatibility")
        try expect(MediaTools.subtitleRequests.last?.method == "compatibility" && MediaTools.subtitleRequests.last?.included == false &&
                   restored.hosted?.prepared.mediaInfo.subtitleTracks.isEmpty == true, "compatibility transcode respects filtering")
        restored.setSubtitlesEnabled(true, for: avi)
        try await until("live toggle keeps Samsung delivery mode") {
            restored.phase == .playing && restored.hosted?.source.subtitlesEnabled == true && restored.hosted?.isSamsungCompatibilityCopy == true
        }
        try expect(MediaTools.subtitleRequests.last?.method == "compatibility" && MediaTools.subtitleRequests.last?.included == true,
                   "toggling a compatible copy retains its known-good video format")
        restored.shutdown()
        let encoded = try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any]
        let rows = encoded?["items"] as? [[String: Any]]
        try expect(rows?.compactMap { $0["subtitlesEnabled"] as? Bool } == [true, false, false, true],
                   "new snapshots encode both choices explicitly")
        let again = PlayerStore(libraryURL: state)
        try expect(again.items.map(\.subtitlesEnabled) == [true, false, false, true],
                   "explicitly re-enabled and disabled preferences persist independently after another launch")
        again.shutdown()
        print("PASS per-episode subtitle policy, live/paused switching, original/Samsung modes, seek, recovery, cancellation and takeover")
    }

    static func checkQueueUpdates(in root: URL) throws {
        let url = root.appendingPathComponent("checkpoint-writes.json")
        let store = PlayerStore(libraryURL: url)
        defer { store.shutdown() }
        let queue = PlayerStore.rootQueue
        let rows = (0..<512).map { QueueItem(id: UUID(), url: root.appendingPathComponent("Row \($0).mp4"), info: nil, position: 0) }
        store.queues[queue] = rows
        for row in rows { store.folderForItem[row.id] = queue }
        let first = rows[0].id
        _ = store.index(first)
        try expect(store.lastKnownRow.count == rows.count, "first lookup should index the queue in one pass")
        store.move(from: IndexSet(integer: 0), to: rows.count)
        guard let index = store.index(first) else { throw CheckError.failure("missing moved row") }
        try expect(index.row == rows.count - 1 && store.lastKnownRow[rows[1].id] == 0, "stale row indexes after reordering")
        var notifications = 0
        let observation = store.objectWillChange.sink { notifications += 1 }
        store[index].listDuration = 30
        try expect(notifications == 1 && store.items.last?.listDuration == 30 && rows[0].listDuration == nil,
                   "metadata must invalidate the view once and preserve independent snapshots")
        observation.cancel()
        store.currentID = first
        store.resumeItems[queue] = first
        store.persist()
        store.record(12)
        store.checkpointProgress()
        store.persistence.finishWrites()
        let checkpoint = url.appendingPathExtension("position")
        let valid = try Data(contentsOf: checkpoint)
        // Force rotation to fail, then enqueue a checkpoint before the main actor
        // receives the asynchronous write error.
        let backup = url.appendingPathExtension("backup")
        let fm = FileManager.default
        try fm.removeItem(at: backup)
        try fm.createDirectory(at: backup, withIntermediateDirectories: false)
        store.persist()
        store.record(27)
        store.checkpointProgress()
        store.persistence.finishWrites()
        let kept = try Data(contentsOf: checkpoint)
        try expect(kept == valid, "failed manifest write overwrote a recoverable checkpoint")
        try fm.removeItem(at: backup)
        store.persist()
        store.record(42)
        store.checkpointProgress()
        store.persistence.finishWrites()
        let latest = try JSONSerialization.jsonObject(with: Data(contentsOf: checkpoint)) as? [String: Any]
        try expect(latest?["seconds"] as? Double == 42, "checkpoints did not resume after successful save")
        print("PASS indexed queue updates, snapshot isolation and durable checkpoints across failed saves")
    }

    static func checkPendingQueueEdits(in root: URL) async throws {
        let store = PlayerStore(libraryURL: root.appendingPathComponent("pending-edits.json"))
        defer { store.shutdown(); MediaTools.delaySubtitlePreparation = false }
        let secondURL = root.appendingPathComponent("films/S1E2.mp4")
        let replacementURL = root.appendingPathComponent("pending-edits-replacement.mp4")
        try Data([2]).write(to: replacementURL)
        store.add([root.appendingPathComponent("films/S1E1.mp4"), secondURL])
        try await until("pending edit fixtures loaded") { store.items.count == 2 }
        let first = store.items[0].id, second = store.items[1].id
        store.selectDevice(UPnP.receiver)
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        store.playOriginal(first)
        try await until("previous title plays") { store.currentID == first && store.phase == .playing }
        let commands = UPnP.commands.count
        for relink in [true, false] {
            store.selection = second
            MediaTools.delaySubtitlePreparation = true
            store.playRemuxed(second)
            try await until("different title being prepared") { store.canCancelPreparation }
            if relink { store.relink(second, to: replacementURL) }
            else { store.remove([second]) }
            MediaTools.delaySubtitlePreparation = false
            await store.commandTail?.value
            try expect(UPnP.commands.count == commands && store.currentID == first && store.phase == .playing,
                       "remove/relink during preparation must keep previous film")
        }
        print("PASS manual queue edits cancel pending remux without interrupting playback")
    }

    static func checkSeriesFolders(in root: URL) async throws {
        let fm = FileManager.default
        let state = root.appendingPathComponent("series-queue.json")
        let store = PlayerStore(libraryURL: state)
        let videos = root.appendingPathComponent("films")
        let URLs = ["S1E1", "S1E2", "S1E10"].map { videos.appendingPathComponent($0 + ".mp4") }
        store.add([URLs[0]])
        try await until("root imports") { store.items.count == 1 }
        let rootRow = store.items[0].id
        guard let series = store.createFolder(named: "Series"),
              let season = store.createFolder(named: "Season", parentID: series) else {
            throw CheckError.failure("Could not create nested series folder")
        }
        store.renameFolder(series, to: "My series")
        try expect(store.selectedFolder?.id == season && store.selectedFolder?.parentID == series, "nested folder selected")
        store.moveItem(rootRow, toFolder: season)
        store.add([URLs[1], URLs[2]])
        try await until("season imports") { store.items.count == 3 }
        try expect(store.items.map(\.title) == ["S1E1","S1E2","S1E10"] && store.items[0].id == rootRow, "move keeps row identity")
        let second = store.items[1].id
        store.selectFolder(nil)
        try expect(store.items.isEmpty, "moving a row removes just its old membership")
        store.selectFolder(season)
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        store.selectDevice(UPnP.receiver)
        store.play(rootRow)
        try await until("play season") { store.currentID == rootRow && store.phase == .playing }
        UPnP.actual.position = 99
        try await until("first episode at end") { store.position >= 99 }
        let commandCount = UPnP.commands.count
        store.selectFolder(nil)
        try expect(store.currentID == rootRow && store.activeItem?.id == rootRow && store.items.isEmpty &&
                   UPnP.commands.count == commandCount, "browsing another folder leaves playback intact")
        UPnP.actual.state = "STOPPED"
        UPnP.actual.position = 100
        try await until("EOF advances from the playing series") { store.currentID == second && store.phase == .playing }
        try expect(store.selectedFolderID == nil && store.items.isEmpty, "auto-next preserves the browsed folder")
        UPnP.actual.position = 24
        try await until("remember time on hidden row") { abs(store.position - 24) < 1 }
        store.selectFolder(season)
        try expect(abs(store.items[1].position - 24) < 1, "origin queue receives active timestamp")
        store.shutdown()

        let restored = PlayerStore(libraryURL: state)
        try expect(restored.selectedFolderID == season && restored.items.map(\.id).prefix(2) == [rootRow, second] &&
                   abs(restored.items[1].position - 24) < 1 &&
                   restored.folders.contains(where: { $0.id == series && $0.name == "My series" }), "folder tree and positions persisted")

        let directory = root.appendingPathComponent("linked")
        let offline = root.appendingPathComponent("unmounted")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        func file(_ name: String) -> URL { directory.appendingPathComponent(name) }
        for name in ["E10.mp4", "E2.mp4", "notes.txt"] { try Data([1]).write(to: file(name)) }
        guard let linked = restored.linkFolder(at: directory, parentID: series) else {
            throw CheckError.failure("Could not link actual directory")
        }
        try await until("linked folder scan", seconds: 6) { restored.items.map(\.title) == ["E2","E10"] }
        let episode = restored.items[0].id
        let untouched = restored.items[1].id
        try expect(restored.items.allSatisfy { !$0.subtitlesEnabled }, "new files discovered in a linked folder start muted")
        restored.setSubtitlesEnabled(true, for: episode)
        restored.remove([episode])
        restored.move(from: IndexSet(integer: 0), to: 2)
        restored.moveItem(episode, toFolder: nil)
        restored.add([URLs[0]])
        try expect(restored.items.map(\.id) == [episode, untouched] && fm.fileExists(atPath: file("E2.mp4").path),
                   "manual queue edits cannot alter a linked directory")
        restored.selection = episode
        restored.selectDevice(UPnP.receiver)
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        restored.playOriginal(episode)
        try await until("play linked episode") { restored.currentID == episode && restored.phase == .playing }
        UPnP.actual.position = 37
        try await until("linked clock recorded") { abs(restored.position - 37) < 1 }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file("E2.mp4").path)
        restored.refreshLinkedFolders()
        try await Task.sleep(for: .milliseconds(850))
        try expect(restored.currentID == episode && restored.phase == .playing, "Finder metadata changes keep playback")
        try fm.moveItem(at: file("E2.mp4"), to: file("E3.mp4"))
        try await until("live rename", seconds: 6) { restored.items.first?.title == "E3" }
        try expect(restored.items[0].id == episode && abs(restored.items[0].position - 37) < 1 &&
                   restored.items[0].subtitlesEnabled && restored.currentID == episode,
                   "rename retains identity, viewing position and subtitle selection")
        try Data([2]).write(to: file("E1.mp4"))
        try await until("new episode event", seconds: 6) { restored.items.map(\.title) == ["E1","E3","E10"] }
        try expect(restored.items.map(\.subtitlesEnabled) == [false, true, false],
                   "a rename keeps its explicit choice and a newly discovered episode starts muted")
        try fm.moveItem(at: directory, to: offline)
        restored.refreshLinkedFolders()
        try await until("linked root follows its Finder rename", seconds: 8) {
            restored.selectedFolder?.directoryURL?.lastPathComponent == offline.lastPathComponent
        }
        try expect(restored.items.count == 3 && restored.items[1].id == episode && restored.currentID == episode,
                   "renamed root keeps playback and row history")
        try fm.moveItem(at: offline, to: directory)
        restored.refreshLinkedFolders()
        try await until("renamed root returns", seconds: 8) {
            restored.selectedFolder?.directoryURL?.lastPathComponent == directory.lastPathComponent
        }
        let wrong = root.appendingPathComponent("unrelated-folder", isDirectory: true)
        try fm.createDirectory(at: wrong, withIntermediateDirectories: true)
        restored.locateLinkedFolder(linked, at: wrong)
        try await until("reject unrelated replacement directory") { restored.message.contains("не найдены прежние серии") }
        try expect(restored.items.count == 3 && restored.currentID == episode, "failed relocation preserves the series")
        let copy = root.appendingPathComponent("copy-of-series", isDirectory: true)
        try fm.copyItem(at: directory, to: copy)
        restored.locateLinkedFolder(linked, at: copy)
        try await until("manual relocation keeps the copied episodes", seconds: 6) {
            restored.selectedFolder?.directoryURL?.lastPathComponent == copy.lastPathComponent && restored.items[1].id == episode
        }
        restored.locateLinkedFolder(linked, at: directory)
        try await until("user can move the series back", seconds: 6) {
            restored.selectedFolder?.directoryURL?.lastPathComponent == directory.lastPathComponent
        }
        try fm.removeItem(at: file("E3.mp4"))
        try await until("active file deleted on disk", seconds: 6) {
            restored.currentID != episode && restored.items.map(\.title) == ["E1","E10"]
        }
        try expect(restored.currentID == nil && restored.items[1].id == untouched, "removing active episode does not auto-play a neighbor")
        restored.shutdown()

        let reopened = PlayerStore(libraryURL: state)
        try expect(reopened.selectedFolderID == linked && reopened.items.map(\.title) == ["E1", "E10"] &&
                   reopened.selectedFolder?.parentID == series, "linked location and visible rows restored on launch")
        reopened.deleteFolder(series)
        try expect(reopened.folders.isEmpty && reopened.selectedFolderID == nil, "recursive removal returns to root")
        try expect(fm.fileExists(atPath: file("E10.mp4").path) && fm.fileExists(atPath: URLs[0].path), "folder removal preserves source files")
        reopened.shutdown()
        print("PASS series tree, moves, persistence, background playback and auto-next, linked directory edits, rename, offline recovery, safe deletion")
    }

    static func main() async {
        UserDefaults.standard.register(defaults: [InterfaceLanguage.preferenceKey: InterfaceLanguage.russian.rawValue])
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func run() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lumacast-session-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let part = CommandLine.arguments.dropFirst().last
        let videos = root.appendingPathComponent("films")
        try FileManager.default.createDirectory(at: videos, withIntermediateDirectories: true)
        if part != "2" { try checkQueueUpdates(in: root) }
        for name in ["S1E10.mp4","S1E2.mp4","S1E1.mp4"] { try Data([0]).write(to: videos.appendingPathComponent(name)) }
        if part != "2" { try await firstPart(in: root) }
        if part != "1" { try await secondPart(in: root) }
    }

    private static func firstPart(in root: URL) async throws {
        let videos = root.appendingPathComponent("films")
        let state = root.appendingPathComponent("queue.json")
        let store = PlayerStore(libraryURL: state)
        store.add([videos]); try await until("folder import") { store.items.count == 3 }
        try expect(store.items.map(\.title) == ["S1E1","S1E2","S1E10"], "natural episode order")
        let first = store.items[0].id, second = store.items[1].id
        let extra = root.appendingPathComponent("inserted.mp4")
        try Data([1]).write(to: extra)
        store.add([extra, videos.appendingPathComponent("S1E2.mp4")], before: second)
        try await until("external drop at insertion anchor") { store.items.count == 4 }
        try expect(store.items.map(\.title) == ["S1E1","inserted","S1E2","S1E10"], "external drop deduplicates and inserts at indicated line")
        store.remove([store.items[1].id])
        try expect(FileManager.default.fileExists(atPath: extra.path), "drop entry removed without touching disk file")
        store.selection = first
        store.move(from: IndexSet(integer: 0), to: 3)
        try expect(store.items.map(\.title) == ["S1E2","S1E10","S1E1"] && store.selection == first, "row move to end keeps selection")
        store.move(from: IndexSet(integer: 2), to: 0)
        try expect(store.items.map(\.title) == ["S1E1","S1E2","S1E10"], "row move to start")
        store.selectDevice(UPnP.receiver)
        UPnP.actual = RendererStatus(state:"PLAYING",position:12,duration:500,uri:URL(string:"http://127.0.0.1/other-film")!)
        store.play(first); try await until("busy receiver consent") { store.requiresTakeover }
        try expect(UPnP.commands.isEmpty, "foreign stream must be untouched")
        store.confirmTakeover(false); try expect(UPnP.commands.isEmpty, "decline leaves receiver alone")
        store.play(first); try await until("repeat selection") { store.requiresTakeover }
        store.confirmTakeover(true); try await until("start first file") { store.phase == .playing && store.currentID == first }
        try expect(UPnP.commands == ["stop","load S1E1","play"], "confirmed start sequence")
        store.move(from: IndexSet(integer: 0), to: 3)
        try expect(store.currentID == first && store.phase == .playing && UPnP.commands.last == "play", "reordering a playing row preserves stream")
        store.move(from: IndexSet(integer: 2), to: 0)

        store.seek(37); try await until("confirmed seek") { abs(store.position - 37) < 1 }
        // A TV that refuses native time seek should reopen a stream at a preceding keyframe.
        UPnP.refuseSeek = true
        store.seek(62); try await until("forward via new source URL", seconds: 12) { abs(store.position - 62) < 1.8 && store.phase == .playing }
        try expect(abs(store.duration - 100) < 0.01, "original film duration after clip seek")
        store.seek(18); try await until("backward across previous cut", seconds: 12) { abs(store.position - 18) < 1.8 && store.phase == .playing }
        UPnP.refuseSeek = false
        store.togglePause(); try await until("confirmed pause") { store.phase == .paused && UPnP.actual.state == "PAUSED_PLAYBACK" }
        UPnP.online = false
        try await until("offline detection", seconds: 7) { store.phase == .reconnecting }
        let freeze = store.position
        UPnP.actual = RendererStatus(state:"STOPPED",position:0,duration:100,uri:nil); UPnP.online = true
        try await until("paused recovery", seconds: 8) { store.phase == .paused && UPnP.actual.state == "PAUSED_PLAYBACK" }
        try expect(abs(store.position - freeze) < 1, "restored timestamp")
        store.togglePause(); try await until("resume") { store.phase == .playing }
        // Preserve a live session after Mac DHCP changes, even while the TV can
        // still play its buffered copy of the old URL.
        let beforeRebind = UPnP.actual.uri
        let beforeRebindClock = store.confirmedPosition
        let priorLoads = UPnP.commands.filter { $0.hasPrefix("load ") }.count
        UPnP.online = false
        try await until("playing recovery") { store.phase == .reconnecting }
        FileServer.reachable = false
        UPnP.firstReportAfterNextPlay = RendererStatus(state: "PLAYING", position: 0, duration: 100, uri: beforeRebind)
        UPnP.online = true
        try await until("rebound to a new HTTP URL", seconds: 7) {
            store.phase == .playing && UPnP.actual.uri != beforeRebind
        }
        try expect(UPnP.commands.filter { $0.hasPrefix("load ") }.count == priorLoads + 1, "one reload after IP change")
        try expect(abs(store.confirmedPosition - beforeRebindClock) < 1 && store.hosted?.url == UPnP.actual.uri,
                   "a stale report of the old URI cannot revoke the recovered stream or change its bookmark")
        UPnP.actual.state = "TRANSITIONING"
        try await until("transitioning is buffering") { store.phase == .buffering }
        UPnP.actual.state = "PLAYING"; UPnP.actual.position = 61
        try await until("movement ends buffering") { store.phase == .playing }
        try await until("responsive receiver with frozen time is buffering", seconds: 7) { store.phase == .buffering }
        let held = store.position
        try await Task.sleep(nanoseconds: 1_100_000_000)
        try expect(store.position == held, "buffering keeps confirmed time")
        UPnP.actual.position = (UPnP.actual.duration ?? 100) - 3
        try await until("playback resumes near end") { store.phase == .playing && store.position >= 97 }
        UPnP.actual.state = "STOPPED"; UPnP.actual.position = 0
        try await until("manual stop near EOF") { store.phase == .paused }
        try expect(store.currentID == first && store.position < 100, "manual stop retained queue row and timestamp")
        store.togglePause()
        try await until("resume manually stopped title") { store.phase == .playing }
        UPnP.actual.position = (UPnP.actual.duration ?? 100) - 1
        try await until("near EOF confirmed") { store.position >= 99 }
        UPnP.actual.state = "STOPPED"; UPnP.actual.position = 0
        try await until("advance once after EOF", seconds: 5) { store.currentID == second && store.phase == .playing }
        UPnP.actual.position = 98
        try await until("confirmed clock near EOF") { store.position >= 98 }
        UPnP.actual.state = "STOPPED"; UPnP.actual.playbackError = true
        try await until("persistent renderer error reported", seconds: 8) { store.phase == .failed }
        try expect(store.currentID == second && store.position == 98, "renderer error retains current episode")
        UPnP.actual.playbackError = false
        store.play(second)
        try await until("replay failed title") { store.currentID == second && store.phase == .playing }
        UPnP.actual.position = 23
        try await until("second film time") { abs(store.position - 23) < 1 }
        FileServer.activeTransfer = store.hosted?.url
        FileServer.keptAliveDuringOutage = false
        UPnP.online = false
        try await until("media data keeps publication alive during control outage", seconds: 39) { FileServer.keptAliveDuringOutage }
        try expect(store.phase == .reconnecting && store.hosted?.server.publishedURL == FileServer.activeTransfer,
                   "control timeout must not interrupt a live transfer")
        FileServer.activeTransfer = nil
        try await until("timed out to device picker after transfer expires", seconds: 6) { store.phase == .awaitingDevice && store.device == nil }
        let count = UPnP.commands.count
        UPnP.online = true
        try await Task.sleep(nanoseconds: 1_400_000_000)
        try expect(UPnP.commands.count == count && store.phase == .awaitingDevice, "no commands until user selects TV")
        try expect(store.currentID == second && abs(store.position - 23) < 1, "keep film and position during outage")
        // A renderer may accept a URI and report a format failure asynchronously.
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        store.selectDevice(UPnP.receiver)
        store.play(first)
        try await until("initial direct start") { store.phase == .playing && store.currentID == first }
        let launches = UPnP.commands.filter { $0.hasPrefix("load ") }.count
        UPnP.actual.state = "STOPPED"
        try await until("one lossless retry", seconds: 8) {
            UPnP.commands.filter { $0.hasPrefix("load ") }.count == launches + 1
        }
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: 0, duration: 100, uri: nil)
        try await until("terminal rejection", seconds: 8) { store.phase == .failed }
        try expect(UPnP.commands.filter { $0.hasPrefix("load ") }.count == launches + 1, "bound media retries")
        store.shutdown()
        let again = PlayerStore(libraryURL: state)
        try expect(again.items.count == 3 && again.items[1].position == 23, "saved queue and resume position")
        let dropped = again.items[2]
        again.selection = dropped.id
        again.remove([dropped.id])
        try expect(again.items.count == 2 && again.selection != dropped.id && FileManager.default.fileExists(atPath: dropped.url.path), "remove only queue entry, preserve file")
        again.shutdown()
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any]
        guard let revision = manifest?["revision"] as? String else { throw CheckError.failure("No queue revision") }
        let checkpoint = ["revision": revision, "itemID": first.uuidString, "seconds": 14.5] as [String: Any]
        let positionURL = state.appendingPathExtension("position")
        let data = try JSONSerialization.data(withJSONObject: checkpoint)
        try data.write(to: positionURL)
        let resumed = PlayerStore(libraryURL: state)
        try expect(resumed.items.first?.position == 14.5, "recover small playback checkpoint after interruption")
        resumed.shutdown()
        var stale = checkpoint
        stale["seconds"] = 2
        try JSONSerialization.data(withJSONObject: stale).write(to: positionURL)
        let afterEdit = PlayerStore(libraryURL: state)
        try expect(afterEdit.items.first?.position == 14.5, "stale checkpoint ignored after queue save")
        afterEdit.shutdown()
        try await checkLegacyPlaybackPreferences(in: root)
        try checkPlaybackPreferencePersistence(in: root)
        try await checkPendingQueueEdits(in: root)
        try await checkSeriesFolders(in: root)
        try await checkLinkedRootRemoval(in: root)
        try await checkSamsungFallback(in: root)
        try await checkSubtitlePolicy(in: root)
        try await checkEmbeddedSubtitleLanguage(in: root)
        try await checkLibraryWork(in: root)
        try await checkTakeoverReuse(in: root)
        try await checkPreparedReplay(in: root)
        try await checkVisibleRowsAndDeletion(in: root)
        try await checkAddressedReceiverRestore(in: root)
        print("PASS queue, occupied receiver, play/pause/seek, paused recovery, EOF, recovery timeout and persistence")
    }

    private static func secondPart(in root: URL) async throws {
        try checkDamagedHierarchy(in: root)
        try await checkFolderResume(in: root)
        try await checkExplicitRemoval(in: root)
        try await checkFolderPlaybackSettings(in: root)
        try await checkCommonFolderTracks(in: root)
        try await checkManualHistory(in: root)
        try await checkBufferingReports(in: root)
        try await checkMissingResume(in: root)
        try await checkFirstFrameResume(in: root)
        try await checkRecoveryAndSeek(in: root)
        try await checkRemoteResumeAndCompletion(in: root)
        try await checkEarlySeekRemoteStopAndOfflineEOF(in: root)
        try await checkWatchedAfterReopen(in: root)
        try await checkManualFilesAndPendingTracks(in: root)
        try await checkSubtitleSelection(in: root)
        try await checkNextEpisodeSettings(in: root)
        try await checkAutoplayAtFractionalEnd(in: root)
        try await checkPreferredSubtitles(in: root)
        try await checkResumeRewind(in: root)
        try await checkIndividualBookmarks(in: root)
        try await checkWatchedRule(in: root)
        try await checkReceiverClockAndRemoteSeek(in: root)
        try await checkRemoteRewindConfirmation(in: root)
        try await checkTransientRendererErrors(in: root)
        try await checkShortRewind(in: root)
        print("PASS session history, tracks, playback transitions and receiver clock")
    }
}
#endif
