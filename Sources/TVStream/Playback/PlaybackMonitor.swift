import Foundation
import OSLog

extension RendererStatus {
    var transportIsIdle: Bool { state == "STOPPED" || state == "NO_MEDIA_PRESENT" }
}

private struct ReceiverPollCadence {
    private var previous: (position: Double, uptime: TimeInterval)?
    private var advancingSamples = 0

    mutating func interval(playingAt position: Double?, duration: Double, uptime: TimeInterval) -> TimeInterval {
        guard let position, duration - position > 8 else {
            previous = nil
            advancingSamples = 0
            return 1
        }
        defer { previous = (position, uptime) }
        // Whole-second renderer clocks can change by one tick more or less
        // than elapsed time. A freeze, remote seek or state change starts over.
        guard let previous, position > previous.position,
              abs((position - previous.position) - (uptime - previous.uptime)) <= 1.25 else {
            advancingSamples = 0
            return 1
        }
        advancingSamples = min(3, advancingSamples + 1)
        return advancingSamples == 3 ? 3 : 1
    }
}

private struct ReceiverErrorObservation {
    private var since: TimeInterval?
    private var previous: (time: Double, uptime: TimeInterval)?

    /// The transport flag and the playhead come from separate TV requests.
    /// An advancing clock on our resource outweighs a stale error flag.
    mutating func hasProgress(_ time: Double?, at now: TimeInterval) -> Bool {
        if since == nil { since = now }
        guard let time else { previous = nil; return false }
        guard let previous else { self.previous = (time, now); return false }
        let elapsed = now - previous.uptime
        let movement = time - previous.time
        if movement == 0 { return false }
        self.previous = (time, now)
        guard movement > 0, movement <= elapsed + 1.25 else { return false }
        since = now
        return true
    }

    func expired(at now: TimeInterval) -> Bool {
        since.map { now - $0 >= 5 } ?? false
    }
}

extension PlayerStore {
    // Receiver clocks may be rounded to seconds, while the container reports
    // fractional frame times and may include a short audio tail.
    private static let endClockTolerance: TimeInterval = 1.25

    private func playbackEnd(of film: HostedFilm) -> Double {
        let duration = film.source.duration
        guard let window = film.windowDuration,
              abs(film.offset + window - duration) <= Self.endClockTolerance else { return duration }
        return film.offset + window
    }

    func foreignSession() {
        releaseUnownedSession(L10n.text("A different video is open on the TV. Your playback position was saved."))
    }

    private func releaseUnownedSession(_ reason: String) {
        _ = invalidate()
        releaseInterruptedFilm()
        wantsPlay = false
        phase = .awaitingDevice
        delivery = ""
        message = reason
        position = confirmedPosition
        scheduleSave()
    }

    private func releaseInterruptedFilm() {
        guard let film = hosted else { return }
        film.server.revoke()
        if film.playbackConfirmed { recentPreparation.remember(film) }
        hosted = nil
    }

    @discardableResult
    func recordReceiverClock(_ state: RendererStatus, for film: HostedFilm, explicitSeek: Bool = false) -> Double? {
        // A renderer can reset RelTime to zero while reopening its decoder. Only
        // a stable playback/paused state can confirm a new position.
        guard !film.awaitingResumeSeek, currentID == film.id, owns(state, film) else { return nil }
        let accepted = state.state == "PAUSED_PLAYBACK" || (state.state == "PLAYING" && (state.position ?? 0) > 0)
        guard film.playbackConfirmed || accepted else { return nil }
        let time = explicitSeek ? film.reportedTime(state, replacing: confirmedPosition)
            : film.confirmedReportedTime(state, replacing: confirmedPosition)
        guard let time else { return nil }
        if !explicitSeek, film.playbackConfirmed, confirmedPosition - time >= 60 {
            Self.log.notice("Receiver confirmed rewind from \(self.confirmedPosition, privacy: .public)s to \(time, privacy: .public)s at media offset \(film.offset, privacy: .public)s")
            positionBeforeRemoteRewind = confirmedPosition
        }
        record(time)
        if accepted {
            confirmPlayback(of: film)
            confirmSubtitleUpdate(film)
        }
        return time
    }

    func confirmSubtitleUpdate(_ film: HostedFilm) {
        guard film.pendingSubtitleConfirmation, hosted === film, film.playbackConfirmed else { return }
        film.pendingSubtitleConfirmation = false
        if film.prepared.subtitleNotice == nil { message = L10n.text("Subtitles updated.") }
    }

    func confirmPlayback(of film: HostedFilm) {
        film.pendingResumePosition = nil
        guard !film.playbackConfirmed, hosted === film, currentID == film.id else { return }
        film.nextEpisode = nil
        film.playbackConfirmed = true
        commitResume(for: film.id)
    }

    func reportsEnd(_ state: RendererStatus, of film: HostedFilm) -> Bool {
        guard state.transportIsIdle, !state.playbackError, owns(state, film),
              let position = state.position, position > 0, film.source.duration > 0 else { return false }
        let remaining = playbackEnd(of: film) - (film.offset + position)
        return (-1...Self.endClockTolerance).contains(remaining)
    }

    /// The previous series can finish before a long encode completes and its
    /// final clock can disappear. Observe its history without taking control of the TV.
    func observePreviousFilm(whilePreparing id: UUID, on device: RendererDevice, state: RendererStatus, ticket: Int) -> Task<Void, Never>? {
        guard let film = hosted, film.id != id, film.device.id == device.id, owns(state, film) else { return nil }
        let observer = Task {
            var sample = state
            var cadence = ReceiverPollCadence()
            while alive(ticket), phase == .preparing, hosted === film, owns(sample, film), !sample.playbackError {
                if reportsEnd(sample, of: film) {
                    completeEpisode(film.id)
                    persist()
                    return
                }
                guard !sample.transportIsIdle else { return }
                let clock = recordReceiverClock(sample, for: film)
                do {
                    let playing = sample.state == "PLAYING" ? clock : nil
                    let interval = cadence.interval(playingAt: playing, duration: film.source.duration, uptime: ProcessInfo.processInfo.systemUptime)
                    let delay = film.awaitingRewindConfirmation ? 0.35 : (sample.state == "PAUSED_PLAYBACK" ? 4 : interval)
                    try await Task.sleep(for: .seconds(delay))
                    guard alive(ticket), phase == .preparing, hosted === film else { return }
                    sample = try await UPnP.status(film.device)
                } catch { return }
            }
        }
        polling = observer
        return observer
    }

    func startPolling(_ film: HostedFilm, ticket: Int) {
        polling?.cancel()
        polling = Task { [weak self] in
            guard let self else { return }
            var missed = 0
            var lastPlayingTime: Double?
            var observingStopped = false
            var sawActiveTransport = false
            var lastMovement = playbackUptime()
            var lastRouteCheck = lastMovement
            var cadence = ReceiverPollCadence()
            var receiverError = ReceiverErrorObservation()
            while alive(ticket) {
                do {
                    var snapshot = try await UPnP.status(film.device)
                    try checked(ticket)
                    if film.stillReportsReplacedResource(snapshot.uri) {
                        try await Task.sleep(for: .milliseconds(250))
                        continue
                    }
                    let isOurs = owns(snapshot, film)
                    if !isOurs { sawActiveTransport = false }
                    let now = playbackUptime()
                    if let started = film.startupTime, now - started > 20 { film.startupTime = nil }
                    if isOurs && !snapshot.playbackError && (snapshot.position ?? 0) > 0 { film.startupTime = nil }
                    if isOurs {
                        film.unidentifiedSince = nil
                        if !snapshot.playbackError && snapshot.state == "PAUSED_PLAYBACK" { film.startupTime = nil }
                    }
                    if !isOurs && snapshot.uri != nil { foreignSession(); return }
                    if snapshot.playbackError {
                        if !film.playbackConfirmed, film.startupTime != nil { await startupRejected(film, ticket: ticket); return }
                        if film.playbackConfirmed {
                            let clock = isOurs && snapshot.state == "PLAYING" ? film.clockTime(snapshot.position) : nil
                            snapshot.playbackError = false
                            let reachedEnd = sawActiveTransport && wantsPlay && duration > 0
                                && duration - confirmedPosition <= 4 && reportsEnd(snapshot, of: film)
                            if reachedEnd { finish(film, withEndStatusError: true); return }
                            if !receiverError.hasProgress(clock, at: now) {
                                if receiverError.expired(at: now) { playbackFailed(film); return }
                                positionSampleTime = nil
                                try await Task.sleep(for: .milliseconds(500))
                                continue
                            }
                        } else { playbackFailed(film); return }
                    } else {
                        receiverError = ReceiverErrorObservation()
                    }
                    // Some containers have no duration, and the receiver may provide
                    // its first complete metadata together with the final STOPPED report.
                    if isOurs, film.source.duration <= 0, let length = snapshot.duration, length.isFinite, length > 0 {
                        film.source.duration = film.offset + length
                    }
                    if isOurs, film.source.duration > 0, duration != film.source.duration { duration = film.source.duration }
                    if snapshot.transportIsIdle {
                        film.clearRewindSample()
                        cadence = ReceiverPollCadence()
                        if film.startupTime != nil {
                            // Some sets briefly report idle between accepting Play and starting their decoder.
                            let firstIdle = film.idleSince ?? now
                            film.idleSince = firstIdle
                            // A receiver fetching video can still be priming its decoder.
                            let grace: TimeInterval = film.server.hasRecentMediaTransfer(at: film.url, within: 5) ? 8 : 1.8
                            if now - firstIdle < grace {
                                try await Task.sleep(nanoseconds: now - firstIdle < 2 ? 350_000_000 : 1_000_000_000)
                                continue
                            }
                            await startupRejected(film, ticket: ticket)
                            return
                        }
                        if isOurs, let time = film.clockTime(snapshot.position), time > confirmedPosition { record(time) }
                        // Some TVs reset their clock to zero on both Stop and EOF. Only infer
                        // EOF from the final whole second of active, advancing playback.
                        let timeLeft = playbackEnd(of: film) - confirmedPosition
                        let clockReset = snapshot.position == nil || snapshot.position == 0
                        if duration > 0, confirmedPosition > 0, wantsPlay {
                            if reportsEnd(snapshot, of: film) || (isOurs && timeLeft <= 0) {
                                finish(film)
                                return
                            }
                            if film.playbackConfirmed, phase == .playing, clockReset,
                               film.clockTime(lastPlayingTime) == confirmedPosition,
                               timeLeft <= Self.endClockTolerance, now - lastMovement < 2.5 {
                                if now - lastMovement >= timeLeft { finish(film); return }
                                // The TV dropped its clock just before the expected end.
                                // Keep the last moving sample for the next idle check.
                                positionSampleTime = nil
                                try await Task.sleep(for: .milliseconds(350))
                                continue
                            }
                        }
                        if phase == .failed { return }
                        let remoteWatchedStop = !observingStopped && sawActiveTransport && isOurs
                            && snapshot.state == "STOPPED" && preferences.watchedRule == .lastTwoMinutes
                            && film.isInWatchedEnding(snapshot)
                        // Some TVs briefly report STOPPED with an empty URI while refilling.
                        // Keep the original listener during that gap; EOF above is immediate.
                        if (wantsPlay && film.playbackConfirmed && (timeLeft > 1 || duration <= 0)) || remoteWatchedStop {
                            let firstIdle = film.idleSince ?? now
                            film.idleSince = firstIdle
                            let stillFetching = snapshot.uri == nil && film.server.hasRecentMediaTransfer(at: film.url, within: 8)
                            if now - firstIdle < 1.5 || stillFetching {
                                if wantsPlay && phase != .buffering { phase = .buffering }
                                lastPlayingTime = nil
                                try await Task.sleep(nanoseconds: now - firstIdle < 2 ? 350_000_000 : 1_000_000_000)
                                continue
                            }
                        }
                        if !observingStopped {
                            if remoteWatchedStop {
                                wantsPlay = false
                                finish(film)
                                message = L10n.text("Marked as watched.")
                                return
                            }
                            phase = .paused
                            wantsPlay = false
                            message = L10n.text("Playback stopped on the TV. You can resume from the same position.")
                            position = confirmedPosition
                            scheduleSave()
                        }
                        guard isOurs else { hosted = nil; return }
                        // Some remotes restart the retained URI without asking the app.
                        // Keep one low-frequency observation, without repeated writes.
                        observingStopped = true
                        lastPlayingTime = nil
                        missed = 0
                        try await Task.sleep(nanoseconds: 5_000_000_000)
                        continue
                    }
                    if observingStopped && isOurs {
                        observingStopped = false
                        message = ""
                    }
                    film.idleSince = nil
                    if !isOurs {
                        film.clearRewindSample()
                        cadence = ReceiverPollCadence()
                        // The control service is responding. An omitted URI is neither a
                        // network failure nor proof that someone else took over the TV.
                        let since = film.unidentifiedSince ?? now
                        film.unidentifiedSince = since
                        // Allow a buffered programme to play without a new GET. A
                        // responsive TV on another input can omit a URI indefinitely.
                        if now - since >= 120, !film.server.hasRecentMediaTransfer(at: film.url, within: 120) {
                            releaseUnownedSession(L10n.text("The TV stopped requesting the video. Your playback position was saved."))
                            return
                        }
                        let waitingPhase: PlaybackPhase = wantsPlay ? .buffering : .paused
                        if phase != waitingPhase { phase = waitingPhase }
                        positionSampleTime = nil
                        lastPlayingTime = nil
                        missed = 0
                        if now - lastRouteCheck >= 5 {
                            lastRouteCheck = now
                            let available = try await mediaRouteAvailable(for: film, to: film.device)
                            try checked(ticket)
                            if !available { startRecovery(film, ticket: ticket); return }
                        }
                        try await Task.sleep(nanoseconds: now - since < 5 ? 1_000_000_000 : 3_000_000_000)
                        continue
                    }
                    sawActiveTransport = snapshot.state == "PLAYING" || snapshot.state == "PAUSED_PLAYBACK"
                    let clock = recordReceiverClock(snapshot, for: film)
                    let playingClock = snapshot.state == "PLAYING" ? clock : nil
                    let interval = cadence.interval(playingAt: playingClock, duration: film.source.duration, uptime: now)
                    if occupied(snapshot), applyPendingSubtitles(to: film, playing: snapshot.state != "PAUSED_PLAYBACK",
                                                                 preserveLiveState: true) { return }
                    if snapshot.state != "PLAYING" || snapshot.position != lastPlayingTime {
                        lastMovement = now
                    }
                    lastPlayingTime = snapshot.state == "PLAYING" ? snapshot.position : nil
                    let nextPhase: PlaybackPhase
                    switch snapshot.state {
                    case "PLAYING":
                        wantsPlay = true
                        if now - lastMovement >= 20, !film.server.hasRecentMediaTransfer(at: film.url, within: 20) {
                            RuntimeLog.shared.record("playback.stalled")
                            phase = .failed
                            position = confirmedPosition
                            offerStreamRestart(film)
                            message = L10n.text("The TV stopped reading the video. Restart playback or check the connection.")
                            return
                        }
                        nextPhase = now - lastMovement >= 4 ? .buffering : .playing
                    case "PAUSED_PLAYBACK":
                        wantsPlay = false
                        nextPhase = .paused
                    case "TRANSITIONING" where wantsPlay:
                        nextPhase = .buffering
                    default:
                        nextPhase = phase
                    }
                    if phase != nextPhase { phase = nextPhase }
                    if phase == .buffering, now - lastRouteCheck >= 5 {
                        lastRouteCheck = now
                        let reachable = try await mediaRouteAvailable(for: film, to: film.device)
                        try checked(ticket)
                        if !reachable { startRecovery(film, ticket: ticket); return }
                    }
                    missed = 0
                    if phase == .playing, playingClock != nil, now == lastMovement {
                        positionSampleInterval = interval
                        positionSampleTime = Date()
                    } else {
                        positionSampleTime = nil
                    }
                    let delay = film.awaitingRewindConfirmation ? 0.35 : (phase == .paused ? 4 : interval)
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    guard alive(ticket) else { return }
                    film.clearRewindSample()
                    cadence = ReceiverPollCadence()
                    sawActiveTransport = false
                    lastPlayingTime = nil
                    positionSampleTime = nil
                    if position != confirmedPosition { position = confirmedPosition }
                    missed += 1
                    if missed >= 2 {
                        Self.logPlaybackError(error, event: "tv.status")
                        if observingStopped && !film.server.hasRecentMediaTransfer(at: film.url, within: 8) {
                            waitForDevice(L10n.text("The connection to the TV was lost. Select a TV to continue."))
                        } else {
                            startRecovery(film, ticket: ticket)
                        }
                        return
                    }
                    try? await Task.sleep(nanoseconds: 750_000_000)
                }
            }
        }
    }

    private func playbackFailed(_ film: HostedFilm) {
        RuntimeLog.shared.record("playback.interrupted")
        position = confirmedPosition
        film.server.revoke()
        hosted = nil
        phase = .failed
        wantsPlay = false
        message = L10n.text("The TV couldn’t continue playback. Your playback position was saved.")
        scheduleSave()
    }

    func startupRejected(_ film: HostedFilm, ticket: Int) async {
        guard hosted === film, let asset = item(film.id) else { return }
        // A receiver can also report STOPPED / ERROR_OCCURRED when the published
        // address disappears during startup. Rebind the same bytes in that case.
        let reachable = (try? await mediaRouteAvailable(for: film, to: film.device)) == true
        guard alive(ticket), hosted === film else { return }
        if !reachable {
            let recoveryTicket = invalidate()
            if phase == .reconnecting {
                RuntimeLog.shared.record("tv.unreachable")
                waitForDevice(L10n.text("Couldn’t restore streaming. Check your network connection and select the TV again."))
                return
            }
            serial(recoveryTicket) { self.startRecovery(film, ticket: recoveryTicket) }
            return
        }
        film.startupTime = nil
        let codec = asset.info?.videoCodec ?? "unknown"
        RuntimeLog.shared.record("playback.no-first-frame")
        Self.log.error("renderer ended before first frame: codec=\(codec, privacy: .public) MIME=\(film.mimeType, privacy: .public) remux=\(film.prepared.isRemuxed, privacy: .public)")
        if retryRejectedFormat(film, playing: wantsPlay) { return }
        _ = invalidate()
        film.server.revoke()
        hosted = nil
        wantsPlay = false
        position = confirmedPosition
        phase = .failed
        if film.isSamsungCompatibilityCopy {
            message = L10n.text("The TV couldn’t play the H.264/AAC copy. Try a different file or TV.")
        } else if film.prepared.isRemuxed && !film.source.forcedOriginal {
            message = L10n.text("The TV couldn’t open the video in the alternate format either. Try a different audio track, file, or TV. \(film.formatDescription)")
        } else {
            message = L10n.text("The TV couldn’t play the original file. Choose “Play in Another Format” from the video menu. \(film.formatDescription)")
        }
        scheduleSave()
    }

    func finish(_ film: HostedFilm, withEndStatusError: Bool = false) {
        guard hosted === film, currentID == film.id else { return }
        cancelNextEpisode()
        expiry?.cancel()
        let wasPlaying = wantsPlay
        wantsPlay = false
        hosted = nil
        film.server.revoke()
        phase = .ended
        position = duration
        confirmedPosition = 0
        let next = completeEpisode(film.id)
        message = L10n.text("Playback ended")
        // EOF is a durable boundary even with auto-next disabled or if loading
        // the next episode fails. Finishing the last episode clears the reminder.
        persist()
        if wasPlaying, let next, let queue = folderForItem[film.id] {
            scheduleNextEpisode(NextEpisode(previousID: film.id, nextID: next.id, queue: queue,
                                            receiverID: film.device.id, previousURL: film.url,
                                            previousDuration: duration,
                                            withEndStatusError: withEndStatusError))
        }
    }

    func waitForDevice(_ reason: String) {
        position = confirmedPosition
        releaseInterruptedFilm()
        device = nil
        wantsPlay = false
        phase = .awaitingDevice
        delivery = ""
        message = reason
        scheduleSave()
        refreshDevices()
    }
}
