import Foundation

enum PlaybackSubtitles: Equatable {
    case off, automatic, preferred(String), folderTrack(FolderTrack, fallbackLanguage: String?), embedded(Int), external(URL)

    func resolved(in tracks: [MediaTrack]) -> Self {
        if case let .folderTrack(preference, fallback) = self {
            if let track = preference.match(in: tracks) { return .embedded(track.index) }
            return fallback.map { Self.preferred($0).resolved(in: tracks) } ?? .automatic
        }
        guard case let .preferred(language) = self else { return self }
        let matching = tracks.filter { FolderPlaybackSettings.languageCode($0.language) == language }
        // The default flag can belong to a forced-only track for foreign dialogue.
        let full = matching.filter { track in
            let roles = track.subtitleRoles ?? []
            return !roles.contains(.forced) && !roles.contains(.commentary)
        }
        let candidates = full.isEmpty ? matching : full
        guard let track = candidates.first(where: \.isDefault) ?? candidates.first else { return .automatic }
        return .embedded(track.index)
    }

    var index: Int? {
        if case let .embedded(index) = self { return index }
        return nil
    }

    var externalURL: URL? {
        if case let .external(url) = self { return url }
        return nil
    }
}

// A sequence of seek windows shares one full, verified source. Stopping an obsolete
// HTTP listener must never delete media that a later backward seek still needs.
final class FullFilm {
    var media: PreparedMedia
    var duration: Double
    var prefersServerSeek = false
    var preparationSettings: PlayerStore.PreparationSettings?
    var sourceRevision: String?
    var preparedRevision: String?
    var selectedAudioIndex: Int?
    var subtitles = PlaybackSubtitles.off
    // Store the user's choice separately from the stream index resolved for these bytes.
    var subtitleSelection = PlaybackSubtitles.off
    var deferredSubtitleSelection: PlaybackSubtitles?
    var subtitlesEnabled: Bool { subtitles != .off }
    var subtitleAttachment: SubtitleAttachment?
    // An explicit SRT choice can supersede an active "original" session, including
    // when playback was stopped on the receiver and preparation must wait for Play.
    var useAttachedSubtitles = false
    var forcedOriginal = false
    var isSamsungCompatibilityCopy = false

    init(_ media: PreparedMedia, duration: Double) {
        self.media = media
        self.duration = media.duration.isFinite && media.duration > 0 ? media.duration : duration
    }

    @MainActor
    func hasCurrentFiles(for settings: PlayerStore.PreparationSettings) async -> Bool {
        let output = media.url
        guard let sourceRevision, (try? await PlayerStore.readRevision(settings.url)) == sourceRevision,
              !Task.isCancelled, media.url == output else { return false }
        if output == settings.url { return true }
        guard let preparedRevision else { return false }
        return (try? await PlayerStore.readRevision(output)) == preparedRevision && media.url == output
    }

    deinit { media.cleanup() }
}

final class HostedFilm {
    let id: UUID
    private(set) var device: RendererDevice
    let source: FullFilm
    let offset: Double
    var prepared: PreparedMedia
    let mimeType: String
    private(set) var server: FileServer
    private(set) var url: URL
    let access: FileAccess
    private let isWindow: Bool
    private var replacedResource: (uri: URL, deadline: ContinuousClock.Instant)?
    private var rewindSample: (time: Double, receivedAt: ContinuousClock.Instant)?
    var awaitingRewindConfirmation: Bool { rewindSample != nil }

    var startupTime: TimeInterval?
    var idleSince: TimeInterval?
    var unidentifiedSince: TimeInterval?
    var allowsAlternateContainer = true
    var allowsSamsungCompatibilityCopy = false
    var nextEpisode: NextEpisode?
    var deferredAudioChange = false
    var isSamsungCompatibilityCopy: Bool { source.isSamsungCompatibilityCopy }
    // A successful Play may precede the first clock sample. Only the latter
    // can confirm a new bookmark, but an accepted stream can already be reused.
    var playAcknowledged = false
    var playbackConfirmed = false
    // A requested start time becomes a bookmark only after the receiver confirms it.
    var pendingResumePosition: Double? {
        didSet { awaitingResumeSeek = pendingResumePosition.map { abs($0 - offset) >= 1 } ?? false }
    }
    var awaitingResumeSeek = false
    var windowDuration: Double? {
        if prepared.duration > 0 { return prepared.duration }
        return source.duration > offset ? source.duration - offset : nil
    }
    var deliveryDescription: String {
        isSamsungCompatibilityCopy ? L10n.text("Compatible format") : ""
    }
    var formatDescription: String {
        let info = prepared.mediaInfo
        var text = L10n.text("The video format is \(info.container) with \(info.videoCodecName).")
        if device.model.uppercased().contains("S92C"), let limitation = info.samsungVideoLimitation {
            text += " " + limitation
        }
        return text
    }

    let byteCount: Int64?
    var pendingSubtitleConfirmation = false

    init(id: UUID, device: RendererDevice, prepared: PreparedMedia, mimeType: String, server: FileServer,
         url: URL, access: FileAccess, duration: Double, source: FullFilm?, offset: Double?, byteCount: Int64?) {
        self.byteCount = byteCount
        self.id = id
        self.device = device
        self.prepared = prepared
        self.mimeType = mimeType
        self.server = server
        self.url = url
        self.access = access
        self.source = source ?? FullFilm(prepared, duration: duration)
        self.offset = offset ?? 0
        isWindow = offset != nil
    }

    func absolute(_ receiverTime: Double) -> Double {
        let value = offset + max(0, receiverTime)
        return source.duration > 0 ? min(value, source.duration) : value
    }

    /// Some renderers leave an old or sentinel RelTime in their transport reports.
    /// Allow one second of duration rounding, including on a rebased seek window.
    func clockTime(_ relative: Double?) -> Double? {
        guard let relative, relative.isFinite, relative >= 0,
              source.duration <= 0 || offset + relative <= source.duration + 1 else { return nil }
        return absolute(relative)
    }

    /// Use the receiver's final sample. A stopped decoder can reset its clock
    /// to zero; neither a saved bookmark nor the UI's running estimate proves a finish.
    func isInWatchedEnding(_ state: RendererStatus) -> Bool {
        guard playbackConfirmed, !state.playbackError,
              state.state == "PLAYING" || state.state == "PAUSED_PLAYBACK" || state.state == "STOPPED",
              let relative = state.position, relative.isFinite, relative > 0,
              source.duration.isFinite, source.duration > 0 else { return false }
        let time = offset + relative
        return time <= source.duration + 1 && time >= max(source.duration - 120, source.duration / 2)
    }

    /// Zero is an ambiguous placeholder during decoder refill. An explicit seek
    /// is confirmed separately, and a paused or advancing clock can report a rewind.
    func reportedTime(_ state: RendererStatus, replacing saved: Double) -> Double? {
        guard !state.playbackError, state.state == "PLAYING" || state.state == "PAUSED_PLAYBACK",
              let time = clockTime(state.position),
              time > offset || state.state == "PAUSED_PLAYBACK" || saved <= offset else { return nil }
        return time
    }

    /// A large rewind reported by the TV becomes durable only after a second
    /// consistent reading. Explicit seeks are confirmed by their command path.
    func confirmedReportedTime(_ state: RendererStatus, replacing saved: Double,
                               at now: ContinuousClock.Instant = .now) -> Double? {
        guard let time = reportedTime(state, replacing: saved) else { rewindSample = nil; return nil }
        guard saved - time >= 60 else { rewindSample = nil; return time }
        if let previous = rewindSample, now - previous.receivedAt <= .seconds(5) {
            let elapsed = previous.receivedAt.duration(to: now)
            let movement = time - previous.time
            if movement >= -1, .seconds(movement) <= elapsed + .seconds(1) {
                guard elapsed >= .milliseconds(200) else { return nil }
                rewindSample = nil
                return time
            }
        }
        rewindSample = (time, now)
        return nil
    }

    func clearRewindSample() { rewindSample = nil }

    func update(device: RendererDevice, url: URL, server replacement: FileServer? = nil) {
        if let replacement {
            server.stop()
            server = replacement
        }
        self.device = device
        self.url = url
        replacedResource = nil
        clearRewindSample()
    }

    func didReplaceResource(at previousURI: URL?) {
        replacedResource = previousURI.flatMap { $0 == url ? nil : ($0, .now + .seconds(6)) }
    }

    /// A renderer can acknowledge the new URI while TrackURI still describes
    /// the episode we just stopped. Its clock belongs to that previous episode.
    func stillReportsReplacedResource(_ uri: URL?) -> Bool {
        guard let previous = replacedResource else { return false }
        if ContinuousClock.now >= previous.deadline || (uri != nil && uri != previous.uri) {
            replacedResource = nil
            return false
        }
        return uri == previous.uri
    }

    deinit {
        server.stop()
        if isWindow { prepared.cleanup() }
    }
}
