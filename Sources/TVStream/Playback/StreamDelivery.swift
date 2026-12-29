import Foundation
import OSLog

extension PlayerStore {
    nonisolated static func readRevision(_ url: URL) async throws -> String {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        return try MediaTools.fileRevision(fresh)
    }

    private func advertisedType(for media: PreparedMedia, on renderer: RendererDevice) -> String {
        let type = media.mimeType.lowercased()
        let alternatives: [String]
        switch type {
        case "video/x-matroska", "video/x-mkv":
            alternatives = [type, "video/x-mkv", "video/x-matroska"]
        case "video/avi", "video/x-avi", "video/x-msvideo", "video/msvideo":
            alternatives = [type, "video/x-msvideo", "video/x-avi", "video/avi", "video/msvideo"]
        default:
            return media.mimeType
        }
        let accepted = (protocolLists[renderer.id] ?? "").split(separator: ",").compactMap { entry -> String? in
            let fields = entry.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
            guard fields.count == 4, fields[0].lowercased() == "http-get" else { return nil }
            return String(fields[2]).lowercased()
        }
        if let match = alternatives.first(where: accepted.contains) { return match }
        if alternatives.contains("video/x-mkv"), renderer.isSamsungTV { return "video/x-mkv" }
        return media.mimeType
    }

    private func publish(_ prepared: PreparedMedia, for asset: QueueItem, to target: RendererDevice, access: FileAccess, duration: Double, source: FullFilm? = nil, offset: Double? = nil) async throws -> HostedFilm {
        let server = FileServer()
        do {
            let includeSubtitles = offset == nil ? asset.subtitlesEnabled : (source?.subtitlesEnabled ?? asset.subtitlesEnabled)
            guard includeSubtitles || prepared.mediaInfo.subtitleTracks.isEmpty else {
                throw PlaybackError(L10n.text("Couldn’t prepare the video without subtitles."))
            }
            guard let host = target.controlURL.host else {
                throw PlaybackError(L10n.text("The TV’s network address is invalid. Select the TV again."))
            }
            let mime = advertisedType(for: prepared, on: target)
            let resourceDuration = prepared.duration > 0 ? prepared.duration : duration - (offset ?? 0)
            let url = try await server.publish(file: prepared.url, mimeType: mime, rendererHost: host, duration: resourceDuration > 0 ? resourceDuration : nil)
            let bytes = await Task.detached {
                (try? prepared.url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            }.value
            try Task.checkCancellation()
            return HostedFilm(id: asset.id, device: target, prepared: prepared, mimeType: mime, server: server, url: url, access: access, duration: duration, source: source, offset: offset, byteCount: bytes)
        } catch {
            // A reused full source owns its own file, including on a failed publication.
            if source == nil || offset != nil { prepared.cleanup() }
            server.stop()
            throw error
        }
    }

    private func prepareFilm(_ asset: QueueItem, info: MediaInfo, subtitles: PlaybackSubtitles, remux: Bool, preferMP4: Bool = false, compatibility: Bool = false, allowVideoFallback: Bool, conversionIndex: Int?, target: RendererDevice, access: FileAccess, ticket: Int) async throws -> HostedFilm {
        let report: @Sendable (Double) -> Void = { [weak self] value in
            Task { @MainActor in
                guard let self, self.alive(ticket), self.phase == .preparing else { return }
                self.preparationProgress = min(1, max(0, value))
            }
        }
        let prepared: PreparedMedia
        let revision = try await Self.readRevision(asset.url)
        try checked(ticket)
        let subtitleURL = subtitles.externalURL
        let subtitleAccess = subtitleURL.map(FileAccess.init)
        defer { withExtendedLifetime(subtitleAccess) {} }
        let audioIndex = conversionIndex ?? asset.audioIndex
        let stripsSubtitles = !asset.subtitlesEnabled && !info.subtitleTracks.isEmpty
        let selectsSubtitles = subtitles.index != nil && (info.subtitleTracks.count != 1 || info.subtitleTracks.first?.isDefault != true)
        let selectsAudio = audioIndex != nil && info.audioTracks.count > 1
        let needsPreparation = compatibility || remux || preferMP4 || stripsSubtitles || subtitleURL != nil
            || selectsSubtitles || selectsAudio || conversionIndex != nil
        if needsPreparation { recentPreparation.clear() }
        // Encodes have their own progress, inactivity prompt and explicit cancellation.
        let resumeDeadline = needsPreparation && skipDeadline != nil
        if resumeDeadline { stopWatchingSkip() }
        canCancelPreparation = needsPreparation
        defer {
            if alive(ticket) {
                canCancelPreparation = false
                if resumeDeadline { watchSkip(ticket: ticket) }
            }
        }
        func copyTracks() async throws -> PreparedMedia {
            do {
                return try await MediaTools.prepare(asset.url, info: info, audioIndex: audioIndex, remux: remux || preferMP4, externalSubtitle: subtitleURL, includeSubtitles: asset.subtitlesEnabled, subtitleIndex: subtitles.index, convertAudioForSamsung: conversionIndex != nil, progress: report)
            } catch {
                try checked(ticket)
                // A specific audio choice must not be silently discarded on fallback.
                guard preferMP4, !remux, audioIndex == nil, subtitleURL == nil else { throw error }
                Self.log.notice("proactive MP4 preparation unavailable; trying original")
                preparationProgress = nil
                var original = try await MediaTools.prepare(asset.url, info: info, audioIndex: nil, remux: false, includeSubtitles: asset.subtitlesEnabled, subtitleIndex: subtitles.index, progress: nil)
                original.allowsContainerRetry = false
                return original
            }
        }
        func encodeCompatibleVideo() async throws -> PreparedMedia {
            preparationProgress = 0
            return try await MediaTools.samsungCompatibilityCopy(asset.url, info: info, audioIndex: audioIndex,
                externalSubtitle: subtitleURL, includeSubtitles: asset.subtitlesEnabled, subtitleIndex: subtitles.index, progress: report)
        }
        var encodedVideo = compatibility
        if compatibility {
            prepared = try await encodeCompatibleVideo()
        } else {
            do { prepared = try await copyTracks() }
            catch is ContainerCopyUnavailable where allowVideoFallback {
                try checked(ticket)
                encodedVideo = true
                prepared = try await encodeCompatibleVideo()
            }
        }
        guard alive(ticket) else { prepared.cleanup(); throw CancellationError() }
        if let subtitleURL, (try? await Self.readRevision(subtitleURL)) != asset.externalSubtitle?.revision {
            prepared.cleanup()
            throw PlaybackError(L10n.text("The subtitle file changed. Choose it again."))
        }
        guard (try? await Self.readRevision(asset.url)) == revision else {
            prepared.cleanup()
            throw PlaybackError(L10n.text("The file changed during preparation. Start playback again."))
        }
        guard alive(ticket) else { prepared.cleanup(); throw CancellationError() }
        let film = try await publish(prepared, for: asset, to: target, access: access, duration: info.duration)
        film.source.sourceRevision = revision
        if prepared.url != asset.url {
            film.source.preparedRevision = try? await Self.readRevision(prepared.url)
        }
        try checked(ticket)
        film.source.selectedAudioIndex = audioIndex
        film.source.subtitles = subtitles
        film.source.subtitleAttachment = subtitleURL == nil ? nil : asset.externalSubtitle
        film.source.isSamsungCompatibilityCopy = encodedVideo
        film.allowsSamsungCompatibilityCopy = allowVideoFallback && !encodedVideo
        return film
    }

    /// The listener is stopped while the user decides. The prepared bytes remain
    /// owned by the question until confirmation, dismissal or session invalidation.
    struct PreparedTakeover {
        let film: HostedFilm
        let settings: PreparationSettings
        let outputRevision: String
    }

    final class Takeover {
        let device: RendererDevice
        let uri: URL?
        private var prepared: PreparedTakeover?

        init(device: RendererDevice, uri: URL?, prepared: PreparedTakeover?) {
            self.device = device
            self.uri = uri
            self.prepared = prepared
        }

        func takePrepared() -> PreparedTakeover? {
            defer { prepared = nil }
            return prepared
        }
    }

    struct PreparationSettings: Equatable {
        let url: URL
        let audio: Int?
        let subtitles: PlaybackSubtitles
        let subtitleRevision: String?
        let remux: Bool
        let original: Bool

        init?(asset: QueueItem, audioIndex: Int?, subtitles: PlaybackSubtitles, request: StartRequest) {
            url = asset.url
            audio = audioIndex
            self.subtitles = subtitles
            if var subtitleURL = subtitles.externalURL {
                subtitleURL.removeAllCachedResourceValues()
                let access = FileAccess(subtitleURL)
                defer { withExtendedLifetime(access) {} }
                guard let revision = try? MediaTools.fileRevision(subtitleURL) else { return nil }
                subtitleRevision = revision
            } else { subtitleRevision = nil }
            remux = request.requestedRemuxBeforeRetry ?? request.remux
            original = request.forceOriginal
        }
    }

    func askForTakeover(_ request: StartRequest, on target: RendererDevice, uri: URL?, prepared: PreparedTakeover?) {
        pendingStart = request
        pendingTakeover = Takeover(device: target, uri: uri, prepared: prepared)
        requiresTakeover = true
        phase = .paused
        preparationProgress = nil
        message = L10n.text("A different video is open on the TV.")
    }

    func deploy(_ request: StartRequest, target: RendererDevice, ticket: Int, formerState: RendererStatus, consent: Takeover? = nil,
                keepActiveFilm: Bool = false) async throws {
        guard var asset = item(request.id) else { throw CancellationError() }
        if request.preserveLiveState, !request.explicitResume, formerState.transportIsIdle,
           let old = hosted, old.device.id == target.id, old.id == request.id {
            if wantsPlay, reportsEnd(formerState, of: old) { finish(old) }
            else { keepStopped(old, deferredAudioChange: !request.changingSubtitles, ticket: ticket) }
            return
        }
        let previousObserver = observePreviousFilm(whilePreparing: request.id, on: target, state: formerState, ticket: ticket)
        defer { previousObserver?.cancel() }
        let access = FileAccess(asset.url)
        let info = try await MediaTools.probe(asset.url)
        try checked(ticket)
        if request.forceOriginal { asset.audioIndex = nil; asset.externalSubtitle = nil }
        else { asset.audioIndex = audioIndex(for: asset, info: info) }
        if let i = index(request.id) {
            if self[i].info?.duration != info.duration { queueMetadataRevision &+= 1 }
            self[i].info = info
            if selectedProbeError?.id == request.id { selectedProbeError = nil }
        }
        let isS92C = target.model.uppercased().contains("S92C")
        let allowVideoFallback = !request.forceOriginal && target.isSamsungTV && info.supportsSamsungCompatibilityCopy
        let compatibility = allowVideoFallback && (request.samsungCompatibilityCopy || (isS92C && info.samsungVideoLimitation != nil))
        if isS92C, !compatibility, let reason = info.samsungCompatibilityIssue(audioIndex: asset.audioIndex) {
            throw PlaybackError(reason)
        }
        let preferMP4 = !request.forceOriginal && !request.remux && target.isSamsungTV
            && info.prefersS92CMP4(audioIndex: asset.audioIndex)
        let selection = subtitleSelection(for: asset, original: request.forceOriginal)
        let subtitles = selection.resolved(in: info.subtitleTracks)
        let conversionIndex = !request.forceOriginal && isS92C
            ? info.samsungAudioConversionIndex(audioIndex: asset.audioIndex) : nil
        let settings = await Task.detached { [asset] in
            PreparationSettings(asset: asset, audioIndex: conversionIndex ?? asset.audioIndex, subtitles: subtitles, request: request)
        }.value
        try checked(ticket)
        if let subtitleURL = subtitles.externalURL {
            guard let revision = settings?.subtitleRevision else {
                throw PlaybackError(L10n.text("Couldn’t read the subtitle file."))
            }
            asset.externalSubtitle?.revision = revision
            if let i = index(asset.id), self[i].externalSubtitle?.url == subtitleURL {
                self[i].externalSubtitle?.revision = revision
            }
        }
        // A server-side seek replaces the HTTP resource but retains the complete
        // verified film. A fresh load can publish that file again from time zero.
        var active: HostedFilm?
        if let film = hosted {
            if !request.rejectedStartupRetry, film.id == asset.id, film.device == target,
                  let settings, film.source.preparationSettings == settings,
                  !compatibility || film.isSamsungCompatibilityCopy,
                  await film.source.hasCurrentFiles(for: settings) { active = film }
        }
        try checked(ticket)
        if keepActiveFilm, let active, active.playbackConfirmed || active.playAcknowledged,
           !active.awaitingResumeSeek, owns(formerState, active), !formerState.playbackError, occupied(formerState) {
            // The requested episode is still on screen. The ordinary Play path
            // verifies ownership again and can resume a pause from the TV remote.
            switch formerState.state {
            case "PLAYING": phase = .playing
            case "PAUSED_PLAYBACK": phase = .paused
            default: phase = .buffering
            }
            message = ""
            setPlayback(true, resume: request)
            return
        }
        var cached = active?.source
        if cached == nil && !request.rejectedStartupRetry && consent == nil {
            cached = await recentPreparation.take(for: settings, device: target, requiresCompatibility: compatibility)
            try checked(ticket)
        }
        var film: HostedFilm
        if let saved = consent?.takePrepared(), saved.settings == settings, saved.film.id == asset.id,
           let revision = saved.film.source.sourceRevision, (try? await Self.readRevision(asset.url)) == revision,
           (try? await Self.readRevision(saved.film.prepared.url)) == saved.outputRevision,
           let host = target.controlURL.host {
            film = saved.film
            let server = FileServer()
            do {
                let url = try await server.publish(file: film.prepared.url, mimeType: film.mimeType, rendererHost: host, duration: film.windowDuration)
                film.update(device: target, url: url, server: server)
            } catch {
                server.stop()
                throw error
            }
        } else if request.fromBeginning, let active, active.offset == 0, active.prepared.url == active.source.media.url {
            film = active
        } else if let cached {
            film = try await publish(cached.media, for: asset, to: target, access: access, duration: info.duration, source: cached)
            cached.prefersServerSeek = false
            cached.subtitles = subtitles
            cached.subtitleAttachment = cached.subtitles.externalURL == nil ? nil : asset.externalSubtitle
            cached.useAttachedSubtitles = false
            film.allowsSamsungCompatibilityCopy = allowVideoFallback && !film.isSamsungCompatibilityCopy
        } else {
            film = try await prepareFilm(asset, info: info, subtitles: subtitles, remux: request.remux, preferMP4: preferMP4,
                                         compatibility: compatibility, allowVideoFallback: allowVideoFallback, conversionIndex: conversionIndex,
                                         target: target, access: access, ticket: ticket)
            film.source.preparationSettings = settings
        }
        film.source.forcedOriginal = request.forceOriginal
        film.source.subtitleSelection = selection
        film.source.deferredSubtitleSelection = nil
        try checked(ticket)

        // Recheck ownership after a potentially long remux. In particular, a new external
        // session that started during preparation must never be replaced automatically.
        let beforeLoad = try await UPnP.status(target)
        try checked(ticket)
        previousObserver?.cancel()
        guard mayLoadNextEpisode(request.nextEpisode, receiver: beforeLoad) else { return }
        if occupied(beforeLoad) && !(hosted.map { $0.device.id == target.id && owns(beforeLoad, $0) } ?? false)
            && (!occupied(formerState) || beforeLoad.uri != formerState.uri) {
            if request.rejectedStartupRetry { foreignSession(); return }
            var prepared: PreparedTakeover?
            if film !== hosted {
                film.server.stop()
                if let settings, let outputRevision = try? await Self.readRevision(film.prepared.url) {
                    prepared = PreparedTakeover(film: film, settings: settings, outputRevision: outputRevision)
                }
            }
            try checked(ticket)
            askForTakeover(request, on: target, uri: beforeLoad.uri, prepared: prepared)
            return
        }
        if let old = hosted, old.device.id == target.id, wantsPlay, reportsEnd(beforeLoad, of: old) {
            if request.preserveLiveState && old.id == request.id {
                finish(old)
                return
            }
            // The current request already specifies the next title. Commit the
            // previous folder's completion without starting another TV command.
            completeEpisode(old.id)
            persist()
        }
        var playOnStart = request.desiredPlaying
        if request.preserveLiveState, let old = hosted, old.id == request.id {
            // The physical remote may have paused or stopped the film while encoding.
            let resumingStopped = request.explicitResume && formerState.transportIsIdle && beforeLoad.transportIsIdle
                && (beforeLoad.uri == nil || beforeLoad.uri == formerState.uri)
            if !occupied(beforeLoad) && !resumingStopped {
                keepStopped(old, deferredAudioChange: !request.changingSubtitles, ticket: ticket)
                return
            }
            if owns(beforeLoad, old) {
                if beforeLoad.state == "PLAYING" { playOnStart = true }
                if beforeLoad.state == "PAUSED_PLAYBACK" {
                    playOnStart = request.explicitResume && formerState.state == "PAUSED_PLAYBACK"
                }
            }
        }
        let previousURI = hosted.flatMap { old in
            old.device.id == target.id && owns(beforeLoad, old) ? beforeLoad.uri : nil
        }
        var continuesLiveFilm = false
        let mustStop = occupied(beforeLoad)
        if mustStop, let old = hosted, old.device.id == target.id, owns(beforeLoad, old) {
            recordReceiverClock(beforeLoad, for: old)
            continuesLiveFilm = old.id == request.id && !old.awaitingResumeSeek
        }
        try await verifyTarget(target, ticket: ticket)
        // Once we stop the TV or replace the hosted film, recovery must verify
        // which URI is actually playing instead of simply resuming the old poller.
        stopWatchingSkip()
        if mustStop {
            try await UPnP.stop(target)
            try checked(ticket)
        }
        let bookmark = item(request.id)?.position ?? asset.position
        let resume: Double
        if request.fromBeginning {
            resume = 0
        } else if request.rejectedStartupRetry, let old = hosted, old.id == request.id, let pending = old.pendingResumePosition {
            resume = pending
        } else {
            let rewind = continuesLiveFilm ? 0 : request.resumeRewind.rawValue
            resume = max(0, bookmark - Double(rewind))
        }
        currentID = request.id
        duration = film.source.duration
        confirmedPosition = duration > 0 ? min(bookmark, duration) : bookmark
        position = confirmedPosition
        wantsPlay = playOnStart
        if !request.rejectedStartupRetry, let old = hosted, old.source !== film.source, owns(beforeLoad, old), !beforeLoad.playbackError {
            recentPreparation.remember(old)
        }
        film.pendingResumePosition = resume
        film.playAcknowledged = false
        film.playbackConfirmed = false
        film.nextEpisode = request.nextEpisode
        film.allowsAlternateContainer = !request.forceOriginal && !request.remux && !film.isSamsungCompatibilityCopy && film.prepared.allowsContainerRetry
        hosted = film
        do {
            // Stop was the only suspension since the last identity check.
            if mustStop { try await verifyTarget(target, ticket: ticket) }
            try await UPnP.load(target, url: film.url, title: asset.title, mime: film.mimeType, duration: film.windowDuration, byteCount: film.byteCount, timeSeek: film.server.supportsTimeSeek)
        } catch {
            try checked(ticket)
            // Network failures must not trigger a long second attempt with a different container.
            guard film.allowsAlternateContainer, Self.isFormatRejection(error) else { throw error }
            guard canContinueNextEpisode(request.nextEpisode) else { return }
            film.allowsAlternateContainer = false
            film = try await prepareFilm(asset, info: info, subtitles: subtitles, remux: true, allowVideoFallback: allowVideoFallback, conversionIndex: conversionIndex,
                                         target: target, access: access, ticket: ticket)
            film.source.preparationSettings = settings
            film.source.subtitleSelection = selection
            try checked(ticket)
            let latest = try await UPnP.status(target)
            try checked(ticket)
            guard canContinueNextEpisode(request.nextEpisode) else { return }
            if let next = request.nextEpisode, !next.receiverAllowsLoad(latest, attemptedURL: hosted?.url) {
                if let staged = hosted, owns(latest, staged), occupied(latest), !latest.playbackError {
                    // Despite the load error, the TV has started the requested URI itself.
                    staged.pendingResumePosition = nil
                    wantsPlay = latest.state != "PAUSED_PLAYBACK"
                    phase = wantsPlay ? .buffering : .paused
                    message = ""
                    startPolling(staged, ticket: ticket)
                } else { foreignSession() }
                return
            }
            if occupied(latest), let old = hosted, !owns(latest, old) { throw PlaybackError(L10n.text("A different video is open on the TV.")) }
            duration = film.source.duration
            confirmedPosition = duration > 0 ? min(bookmark, duration) : bookmark
            position = confirmedPosition
            film.pendingResumePosition = resume
            film.allowsAlternateContainer = false
            film.nextEpisode = request.nextEpisode
            hosted = film
            try await verifyTarget(target, ticket: ticket)
            try await UPnP.load(target, url: film.url, title: asset.title, mime: film.mimeType, duration: film.windowDuration, byteCount: film.byteCount, timeSeek: film.server.supportsTimeSeek)
        }
        try checked(ticket)
        guard canContinueNextEpisode(request.nextEpisode) else { return }
        film.pendingSubtitleConfirmation = request.changingSubtitles && subtitles.externalURL != nil
        film.didReplaceResource(at: previousURI)
        delivery = film.deliveryDescription
        preparationProgress = nil
        if let i = index(request.id), !request.rejectedStartupRetry, !request.forceOriginal {
            self[i].wantsRemux = request.remux
        }
        Self.log.info("published codec=\(info.videoCodec, privacy: .public) MIME=\(film.mimeType, privacy: .public) remux=\(film.prepared.isRemuxed, privacy: .public)")
        if playOnStart { film.startupTime = playbackUptime() }
        // An acknowledged Load/Play can still fail or keep the old playhead.
        // Commit the restart (including a rewind clamped to zero) after checking the TV.
        try await startLoaded(film, resume: resume, playing: playOnStart, ticket: ticket,
                              verifyStartPosition: resume == 0 && bookmark > 0)
    }

    private func keepStopped(_ film: HostedFilm, deferredAudioChange: Bool, ticket: Int) {
        if deferredAudioChange { film.deferredAudioChange = true }
        phase = .paused
        wantsPlay = false
        preparationProgress = nil
        message = L10n.text("Playback stopped on the TV. Your settings were saved.")
        startPolling(film, ticket: ticket)
    }

    func ownedStatus(_ film: HostedFilm, ticket: Int) async throws -> RendererStatus {
        let state = try await UPnP.status(film.device)
        try checked(ticket)
        guard owns(state, film) else {
            if occupied(state) && state.uri != nil {
                foreignSession()
                throw CancellationError()
            }
            throw PlaybackError(L10n.text("The TV has yet to report which video is open."))
        }
        return state
    }

    /// SetAVTransportURI and Play can return before the renderer exposes the new
    /// TrackURI or accepts the next transport command. Wait only during startup.
    private func startupStatus(_ film: HostedFilm, allowStopped: Bool = false, ticket: Int) async throws -> RendererStatus {
        let until = ContinuousClock.now + .seconds(6)
        var ownedStopped = false
        repeat {
            let state = try await UPnP.status(film.device)
            try checked(ticket)
            if film.stillReportsReplacedResource(state.uri) {
                try await Task.sleep(for: .milliseconds(250))
                continue
            }
            let isOurs = owns(state, film)
            ownedStopped = isOurs && state.state == "STOPPED"
            if isOurs {
                if state.playbackError {
                    if !film.playbackConfirmed, film.pendingResumePosition != nil, hosted === film {
                        await startupRejected(film, ticket: ticket)
                        throw CancellationError()
                    }
                    throw PlaybackError(L10n.text("The TV couldn’t open the file. Try “Play in Another Format.”"))
                }
                if state.state == "PLAYING" || state.state == "PAUSED_PLAYBACK" || (allowStopped && state.state == "STOPPED") {
                    return state
                }
            } else if state.uri != nil && occupied(state) {
                foreignSession()
                throw CancellationError()
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        } while ContinuousClock.now < until
        if ownedStopped, film.startupTime != nil, !film.playbackConfirmed, film.pendingResumePosition != nil, hosted === film {
            await startupRejected(film, ticket: ticket)
            throw CancellationError()
        }
        throw PlaybackError(L10n.text("The TV didn’t confirm playback. Check whether the video has started."))
    }

    private func playLoaded(_ film: HostedFilm, ticket: Int) async throws {
        for attempt in 0..<3 {
            guard canContinueNextEpisode(film.nextEpisode) else { throw CancellationError() }
            do {
                try await verifyTarget(film.device, ticket: ticket)
                try await UPnP.play(film.device)
                try checked(ticket)
                return
            } catch RendererError.soap(let code, _) where code == 701 && attempt < 2 {
                // Transition not available. A receiver may also start automatically.
                try await Task.sleep(nanoseconds: 300_000_000)
                let state = try await startupStatus(film, allowStopped: true, ticket: ticket)
                guard canContinueNextEpisode(film.nextEpisode) else { throw CancellationError() }
                if state.state == "PLAYING" { return }
            }
        }
    }

    private func pauseLoaded(_ film: HostedFilm, ticket: Int) async throws {
        let state = try await startupStatus(film, ticket: ticket)
        if state.state != "PAUSED_PLAYBACK" {
            try await verifyTarget(film.device, ticket: ticket)
            try await UPnP.pause(film.device)
            try checked(ticket)
        }
    }

    struct SeekResult {
        let film: HostedFilm
        let playing: Bool
    }

    // Public and persisted times are always absolute title times. Only the wire protocol
    // takes positions relative to the current HTTP resource.
    func seekOwned(_ film: HostedFilm, to target: Double, state: RendererStatus,
                           playing: Bool, ticket: Int, restoringBookmark: Bool = false) async throws -> SeekResult {
        film.clearRewindSample()
        let relative = target - film.offset
        let current = film.reportedTime(state, replacing: restoringBookmark ? target : confirmedPosition)
        if let current, abs(current - target) < 0.85 {
            if restoringBookmark { record(current) }
            else { recordReceiverClock(state, for: film, explicitSeek: true) }
            return SeekResult(film: film, playing: playing)
        }
        if relative >= 0 && !film.source.prefersServerSeek {
            do {
                try await verifyTarget(film.device, ticket: ticket)
                let position = try await UPnP.seek(film.device, seconds: relative, expectedURI: film.url)
                try checked(ticket)
                record(film.absolute(position))
                if state.state == "PAUSED_PLAYBACK" || (state.state == "PLAYING" && position > 0) {
                    confirmPlayback(of: film)
                }
                return SeekResult(film: film, playing: playing)
            } catch RendererError.seekUnavailable {
                try checked(ticket)
                film.source.prefersServerSeek = true
            }
        }
        return try await switchWindow(film, target: target, playing: playing, ticket: ticket, restoringBookmark: restoringBookmark)
    }

    private func switchWindow(_ old: HostedFilm, target: Double, playing: Bool, ticket: Int, restoringBookmark: Bool) async throws -> SeekResult {
        guard let asset = item(old.id), old.source.duration > 0 else {
            throw PlaybackError(L10n.text("Seeking is unavailable because the video’s duration is unknown."))
        }
        _ = try await ownedStatus(old, ticket: ticket)
        beginPreparation()
        preparingResumeSeek = restoringBookmark
        canCancelPreparation = true
        let report: @Sendable (Double) -> Void = { [weak self] progress in
            Task { @MainActor in
                guard let self, self.alive(ticket), self.phase == .preparing else { return }
                self.preparationProgress = min(1, max(0, progress))
            }
        }
        defer {
            if alive(ticket) {
                preparingResumeSeek = false
                canCancelPreparation = false
                preparationProgress = nil
            }
        }
        let window = try await MediaTools.slice(old.source.media, at: target, duration: old.source.duration, progress: report)
        guard alive(ticket) else { window.media.cleanup(); throw CancellationError() }
        guard window.start.isFinite, window.start >= 0, window.start < old.source.duration else {
            window.media.cleanup()
            throw PlaybackError(L10n.text("Couldn’t find a frame at that position. Try a different time."))
        }
        let next = try await publish(window.media, for: asset, to: old.device, access: old.access,
                                     duration: old.source.duration, source: old.source, offset: window.start)
        try checked(ticket)
        // The old resource has remained playable throughout local processing. Before
        // replacing anything, recheck that the TV still has our film, and honor its remote.
        let latest = try await ownedStatus(old, ticket: ticket)
        if latest.state == "STOPPED" || latest.state == "NO_MEDIA_PRESENT" {
            throw PlaybackError(L10n.text("Playback stopped on the TV. Seeking was canceled."))
        }
        let resumedRemotely = !restoringBookmark && latest.state == "PLAYING"
        let shouldPlay = (playing || resumedRemotely) && latest.state != "PAUSED_PLAYBACK"
        if !restoringBookmark { recordReceiverClock(latest, for: old) }
        // After Stop the old URI can no longer be resumed in place.
        canCancelPreparation = false
        preparingResumeSeek = false
        try await verifyTarget(old.device, ticket: ticket)
        try await UPnP.stop(old.device)
        try checked(ticket)
        next.pendingSubtitleConfirmation = old.pendingSubtitleConfirmation
        next.allowsAlternateContainer = false
        hosted = next
        try await verifyTarget(next.device, ticket: ticket)
        try await UPnP.load(next.device, url: next.url, title: asset.title, mime: next.mimeType,
                            duration: next.windowDuration, byteCount: next.byteCount, timeSeek: next.server.supportsTimeSeek)
        try checked(ticket)
        next.didReplaceResource(at: latest.uri)
        try await playLoaded(next, ticket: ticket)
        if !shouldPlay { try await pauseLoaded(next, ticket: ticket) }
        delivery = next.deliveryDescription
        // A successful Play alone does not guarantee the renderer accepted the new URI.
        let confirmed = try await startupStatus(next, ticket: ticket)
        try checked(ticket)
        record(next.reportedTime(confirmed, replacing: next.offset) ?? next.offset)
        confirmPlayback(of: next)
        Self.log.info("started seek window MIME=\(next.mimeType, privacy: .public)")
        return SeekResult(film: next, playing: shouldPlay && confirmed.state == "PLAYING")
    }

    func startLoaded(_ film: HostedFilm, resume: Double, playing: Bool, ticket: Int, verifyStartPosition: Bool = false) async throws {
        let resume = film.source.duration > 0 ? min(resume, max(0, film.source.duration - 0.25)) : resume
        film.pendingResumePosition = resume
        if verifyStartPosition { film.awaitingResumeSeek = true }
        try await playLoaded(film, ticket: ticket)
        if !playing { try await pauseLoaded(film, ticket: ticket) }
        var result = SeekResult(film: film, playing: playing)
        let needsSeek = film.awaitingResumeSeek
        if needsSeek {
            do {
                let live = try await startupStatus(film, ticket: ticket)
                result = try await seekOwned(film, to: resume, state: live, playing: playing, ticket: ticket, restoringBookmark: true)
            } catch {
                try checked(ticket)
                let active = hosted ?? film
                active.playbackConfirmed = false
                active.pendingResumePosition = resume
                active.awaitingResumeSeek = true
                if let live = try? await UPnP.status(active.device), owns(live, active) {
                    do {
                        try await verifyTarget(active.device, ticket: ticket)
                        try await UPnP.pause(active.device)
                    } catch {
                        try await verifyTarget(active.device, ticket: ticket)
                        try? await UPnP.stop(active.device)
                    }
                }
                try checked(ticket)
                // Preserve the bookmark even if a renderer briefly started its file at zero.
                position = confirmedPosition
                canRestartFromBeginning = true
                wantsPlay = false
                phase = .failed
                message = Self.failureMessage(error, fallback: L10n.text("Couldn’t resume from your saved position."), event: "playback.resume")
                return
            }
        }
        try checked(ticket)
        result.film.playAcknowledged = true
        if needsSeek {
            confirmPlayback(of: result.film)
        } else {
            // Play can be acknowledged before a decoder rejects the very first
            // frame. The monitor commits a new bookmark on a confirmed clock or pause.
            scheduleSave()
        }
        phase = result.playing ? .playing : .paused
        wantsPlay = result.playing
        message = result.film.prepared.subtitleNotice ?? ""
        // A bookmark seek may already have confirmed playback. Consume the
        // subtitle notice only after the load has finished updating its status.
        confirmSubtitleUpdate(result.film)
        startPolling(result.film, ticket: ticket)
    }
}
