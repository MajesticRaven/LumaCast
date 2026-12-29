import Foundation
import OSLog

extension PlayerStore {
    var canStopPlayback: Bool {
        hosted != nil || currentID != nil || loadingRequest != nil || pendingStart != nil || waitingStart != nil
    }

    func stopPlayback() {
        guard canStopPlayback else { return }
        if let film = hosted, phase.playingOrBuffering || phase == .paused {
            recentPreparation.remember(film)
        }
        checkpointProgress()
        waitingStart = nil
        endSession(clearID: true, userStopped: true)
        message = L10n.text("Playback stopped.")
    }

    func play(_ id: UUID? = nil) {
        guard canEditLibrary else { return }
        guard let selected = item(id ?? selection ?? currentID) else { message = L10n.text("Add a video to the queue."); return }
        remember(selected.id, in: folderForItem[selected.id] ?? displayedQueue)
        startPlayback(of: selected)
    }

    func startPlayback(of selected: QueueItem) {
        guard canEditLibrary else { return }
        if preparingEpisodeID == selected.id { return }
        if let request = waitingStart, request.id == selected.id, device != nil {
            begin(request)
            return
        }
        let request = StartRequest(id: selected.id, remux: selected.wantsRemux, desiredPlaying: true,
                                   resumeRewind: preferences.resumeRewind)
        if let film = hosted, film.id == selected.id, phase.playingOrBuffering || phase == .paused {
            if applyPendingSubtitles(to: film, playing: true, preserveLiveState: true, explicitResume: true,
                                     resumeRewind: request.resumeRewind) { return }
            setPlayback(true, resume: request)
        } else {
            let returning = loadingRequest != nil && loadingRequest?.id != selected.id && hosted?.id == selected.id
            begin(request, keepActiveFilm: returning)
        }
    }

    func playRemuxed(_ id: UUID? = nil) {
        guard canEditLibrary else { return }
        guard let asset = item(id ?? selection ?? currentID),
              !isPreparingPlayback(of: asset, remux: true) else { return }
        let id = asset.id
        remember(id, in: folderForItem[id] ?? displayedQueue)
        begin(StartRequest(id: id, remux: true, desiredPlaying: true, resumeRewind: preferences.resumeRewind))
    }

    func playOriginal(_ id: UUID? = nil) {
        guard canEditLibrary else { return }
        guard let i = index(id ?? selection ?? currentID) else { return }
        guard !isPreparingPlayback(of: self[i], remux: false, forceOriginal: true) else { return }
        let id = self[i].id
        remember(id, in: folderForItem[id] ?? displayedQueue)
        begin(StartRequest(id: id, remux: false, desiredPlaying: true, forceOriginal: true, resumeRewind: preferences.resumeRewind))
    }

    var preparingEpisodeID: UUID? {
        phase == .preparing ? (loadingRequest?.id ?? currentID) : nil
    }

    func trackControlsBusy(for id: UUID) -> Bool {
        preparingEpisodeID == id || (phase == .reconnecting && currentID == id)
    }

    func isPreparingPlayback(of item: QueueItem, remux: Bool, forceOriginal: Bool = false) -> Bool {
        guard phase == .preparing, let pending = loadingRequest else { return false }
        return pending.id == item.id && pending.remux == remux && pending.forceOriginal == forceOriginal
    }

    func setSubtitlesEnabled(_ enabled: Bool, for id: UUID) {
        guard canEditLibrary else { return }
        guard let i = index(id), self[i].subtitlesEnabled != enabled else { return }
        self[i].subtitlesEnabled = enabled
        updatePlaybackSubtitles(for: self[i])
    }

    func subtitleSelection(for asset: QueueItem, original: Bool) -> PlaybackSubtitles {
        guard asset.subtitlesEnabled else { return .off }
        if let index = asset.subtitleIndex { return .embedded(index) }
        if !original, let url = asset.externalSubtitle?.url { return .external(url) }
        let language = preferredSubtitleLanguage(for: asset)
        if let track = settings(for: asset).subtitleTrack { return .folderTrack(track, fallbackLanguage: language) }
        return language.map(PlaybackSubtitles.preferred) ?? .automatic
    }

    func subtitleLanguagePreferenceChanged(in queue: UUID? = nil) {
        guard let asset = item(loadingRequest?.id ?? hosted?.id), asset.subtitlesEnabled, asset.subtitleIndex == nil,
              queue.map({ folderForItem[asset.id] == $0 }) ?? (settings(for: asset).subtitleLanguage == nil) else { return }
        let original = loadingRequest?.forceOriginal ?? (hosted?.source.forcedOriginal == true && hosted?.source.useAttachedSubtitles == false)
        guard asset.externalSubtitle == nil || original else { return }
        updatePlaybackSubtitles(for: asset)
    }

    func selectSubtitleTrack(_ index: Int?, for id: UUID) {
        guard canEditLibrary else { return }
        guard let i = self.index(id) else { return }
        if let index, self[i].info?.subtitleTracks.contains(where: { $0.index == index }) != true { return }
        if hosted?.id == id {
            hosted?.pendingSubtitleConfirmation = false
            if message == L10n.text("Subtitles updated.") { message = "" }
        }
        subtitleChecks.removeValue(forKey: id)?.cancel()
        if subtitleSelectionError?.episode == id { subtitleSelectionError = nil }
        let useAttachment = index == nil && self[i].externalSubtitle != nil
        guard self[i].subtitleIndex != index || (useAttachment && hosted?.id == id && hosted?.source.forcedOriginal == true) else { return }
        self[i].subtitleIndex = index
        updatePlaybackSubtitles(for: self[i], choosingAttachment: useAttachment, selectionOnly: true)
    }

    private func updatePlaybackSubtitles(for asset: QueueItem, choosingAttachment: Bool = false, selectionOnly: Bool = false) {
        scheduleSave()
        if hosted?.id == asset.id { hosted?.source.deferredSubtitleSelection = nil }
        if selectionOnly, let film = hosted, film.id == asset.id, film.source.forcedOriginal {
            film.source.useAttachedSubtitles = choosingAttachment
        }
        if selectionOnly && !asset.subtitlesEnabled { return }

        if var request = loadingRequest, request.id == asset.id {
            // Once the next URI is on its way, finish its Load/Play and bookmark seek.
            // The monitor applies the latest captions after confirming ownership.
            if nextEpisodeAlreadyPublished(request) { return }
            if choosingAttachment { request.forceOriginal = false }
            // Undoing a subtitle-only change before publication can keep the original URI.
            if request.changingSubtitles, let film = hosted, film.id == asset.id,
               !subtitleFileChanged(asset, on: film),
               subtitleSelection(for: asset, original: request.forceOriginal).resolved(in: asset.info?.subtitleTracks ?? []) == film.source.subtitles {
                cancelPendingPlayback()
            } else {
                // A concurrent audio change still needs a copy with the latest preference.
                begin(request)
            }
            return
        }
        guard let film = hosted, film.id == asset.id, loadingRequest == nil, !requiresTakeover,
              phase.playingOrBuffering || phase == .paused else { return }
        _ = applyPendingSubtitles(to: film, playing: phase.playingOrBuffering, preserveLiveState: true)
    }

    private func subtitleFileChanged(_ asset: QueueItem, on film: HostedFilm) -> Bool {
        guard let attachment = asset.externalSubtitle, let revision = attachment.revision,
              film.source.subtitles.externalURL == attachment.url else { return false }
        return revision != film.source.preparationSettings?.subtitleRevision
    }

    @discardableResult
    func applyPendingSubtitles(to film: HostedFilm, playing: Bool, preserveLiveState: Bool,
                               explicitResume: Bool = false, resumeRewind: ResumeRewind = .exact) -> Bool {
        guard let asset = item(film.id) else { return false }
        let original = film.source.forcedOriginal && !film.source.useAttachedSubtitles
        let selection = subtitleSelection(for: asset, original: original)
        let replaced = selection.externalURL != nil && subtitleFileChanged(asset, on: film)
        guard replaced || selection != film.source.subtitleSelection,
              explicitResume || selection != film.source.deferredSubtitleSelection else { return false }
        let desired = selection.resolved(in: asset.info?.subtitleTracks ?? [])
        if !replaced && desired == film.source.subtitles {
            film.source.subtitleSelection = selection
            return false
        }
        // If neither source can contribute a subtitle track, the running bytes
        // already satisfy either preference. Keep the existing receiver session.
        if asset.info?.subtitleTracks.isEmpty == true, film.source.media.mediaInfo.subtitleTracks.isEmpty,
           desired.externalURL == nil, desired.index == nil {
            film.source.subtitles = desired
            film.source.subtitleSelection = selection
            return false
        }
        let request = StartRequest(id: asset.id, remux: asset.wantsRemux, desiredPlaying: playing,
                                   forceOriginal: original,
                                   preserveLiveState: preserveLiveState,
                                   explicitResume: explicitResume,
                                   samsungCompatibilityCopy: film.isSamsungCompatibilityCopy,
                                   changingSubtitles: true, resumeRewind: resumeRewind)
        begin(request)
        return true
    }

    private func restoreActiveSubtitleSetting(_ request: StartRequest?, from film: HostedFilm?) {
        guard let request, let film, film.id == request.id, let i = index(film.id) else { return }
        film.source.useAttachedSubtitles = false
        let original = film.source.forcedOriginal
        let selection = subtitleSelection(for: self[i], original: original)
        guard subtitleFileChanged(self[i], on: film) || selection.resolved(in: self[i].info?.subtitleTracks ?? []) != film.source.subtitles else {
            film.source.subtitleSelection = selection
            return
        }
        var row = self[i]
        row.subtitlesEnabled = film.source.subtitlesEnabled
        if row.subtitlesEnabled {
            row.subtitleIndex = film.source.subtitleSelection.index
            if row.subtitleIndex == nil && !original { row.externalSubtitle = film.source.subtitleAttachment }
        }
        self[i] = row
        // An inherited language may have changed for the whole folder. Keep that preference
        // and the existing stream after a cancellation, without retrying on every TV poll.
        film.source.deferredSubtitleSelection = subtitleSelection(for: row, original: original)
        scheduleSave()
    }

    func setExternalSubtitle(_ url: URL?, for id: UUID) {
        guard canEditLibrary else { return }
        subtitleChecks.removeValue(forKey: id)?.cancel()
        if subtitleSelectionError?.episode == id { subtitleSelectionError = nil }
        guard !shuttingDown, let i = index(id) else { return }
        guard let url else {
            updateSubtitleAttachment(nil, at: i)
            return
        }
        let videoURL = self[i].url
        subtitleChecks[id] = Task { [weak self] in
            let access = FileAccess(url)
            defer { withExtendedLifetime(access) {} }
            var failure: Error?
            var attachment: SubtitleAttachment?
            do {
                try await MediaTools.validateExternalSubtitle(url)
                attachment = try await Task.detached {
                    var value = SubtitleAttachment(url: url, bookmark: FileAccess.makeBookmark(url))
                    value.revision = try await Self.readRevision(url)
                    return value
                }.value
            }
            catch { failure = error }
            guard !Task.isCancelled, let self else { return }
            self.subtitleChecks[id] = nil
            guard !self.shuttingDown, let i = self.index(id), self[i].url == videoURL else { return }
            if let failure {
                self.subtitleSelectionError = (id, Self.failureMessage(failure, fallback: L10n.text("Couldn’t read the subtitle file."), event: "subtitles.read"))
                return
            }
            self.updateSubtitleAttachment(attachment, at: i)
        }
    }

    private func updateSubtitleAttachment(_ attachment: SubtitleAttachment?, at i: ItemIndex) {
        var row = self[i]
        let choose = attachment != nil
        guard choose || row.externalSubtitle != nil else { return }
        row.externalSubtitle = attachment
        if choose { row.subtitleIndex = nil }
        self[i] = row
        if row.subtitleIndex != nil { scheduleSave(); return }
        updatePlaybackSubtitles(for: row, choosingAttachment: choose, selectionOnly: true)
    }

    func selectAudio(_ stream: Int?, inheritFromFolder: Bool = false) {
        guard canEditLibrary else { return }
        guard let i = index(selection) else { return }
        if let stream, self[i].info?.audioTracks.contains(where: { $0.index == stream }) != true { return }
        let old = self[i]
        var item = old
        item.audioIndex = stream
        item.explicitAutomaticAudio = stream == nil && !inheritFromFolder
        let changed = item.audioIndex != old.audioIndex || item.explicitAutomaticAudio != old.explicitAutomaticAudio
        if changed { self[i] = item }
        if let info = item.info {
            let desired = audioIndex(for: item, info: info)
            if let film = hosted, film.id == item.id, loadingRequest == nil, !requiresTakeover {
                // Folder preferences can change while the receiver keeps playing its previous track.
                if needsAudioChange(on: film, desired: desired, info: info) { restartWithCurrentTracks(i) }
                else if changed { scheduleSave() }
                return
            }
            if audioIndex(for: old, info: info) == desired {
                if changed { scheduleSave() }
                return
            }
        }
        if changed { restartWithCurrentTracks(i) }
    }

    func folderAudioPreferenceChanged(in queue: UUID, from previous: FolderPlaybackSettings) {
        guard let i = index(loadingRequest?.id ?? hosted?.id), i.queue == queue,
              self[i].inheritsFolderAudio, let info = self[i].info else { return }
        let desired = audioIndex(for: self[i], info: info)
        if let request = loadingRequest {
            guard !request.forceOriginal, previous.audioIndex(in: info.audioTracks) != desired else { return }
        } else {
            guard let film = hosted, !film.source.forcedOriginal, !requiresTakeover,
                  needsAudioChange(on: film, desired: desired, info: info) else { return }
        }
        restartWithCurrentTracks(i)
    }

    private func needsAudioChange(on film: HostedFilm, desired: Int?, info: MediaInfo) -> Bool {
        let convertsAudio = !film.source.forcedOriginal && film.device.model.uppercased().contains("S92C")
        let deliveredIndex = convertsAudio ? info.samsungAudioConversionIndex(audioIndex: desired) ?? desired : desired
        return film.source.selectedAudioIndex != deliveredIndex
    }

    private func nextEpisodeAlreadyPublished(_ request: StartRequest) -> Bool {
        request.nextEpisode != nil && currentID == request.id && hosted?.id == request.id
    }

    private func restartWithCurrentTracks(_ i: ItemIndex) {
        scheduleSave()
        if var request = loadingRequest, request.id == self[i].id {
            if nextEpisodeAlreadyPublished(request) { return }
            request.forceOriginal = false
            request.changingSubtitles = false
            begin(request)
            return
        }
        if self[i].id == currentID && (phase.playingOrBuffering || phase == .paused) {
            begin(StartRequest(id: self[i].id, remux: self[i].wantsRemux, desiredPlaying: phase.playingOrBuffering,
                               preserveLiveState: hosted != nil,
                               samsungCompatibilityCopy: hosted?.isSamsungCompatibilityCopy == true))
        }
    }

    func cancelPreparation() {
        guard canCancelPreparation else { return }
        cancelPendingPlayback()
    }

    func cancelPendingPlayback() {
        if preparingResumeSeek {
            // A newly loaded URI may still be playing from zero while its bookmark
            // window is prepared. Preserve the bookmark instead of polling that clock.
            hosted?.playbackConfirmed = false
            endSession(clearID: false)
            message = L10n.text("Preparation was canceled. Your playback position was saved.")
            return
        }
        restoreActiveSubtitleSetting(loadingRequest ?? pendingStart, from: hosted)
        let ticket = invalidate()
        message = L10n.text("Preparation was canceled.")
        if let old = hosted {
            phase = wantsPlay ? .playing : .paused
            startPolling(old, ticket: ticket)
        } else {
            phase = currentID == nil ? .idle : .paused
        }
    }

    func confirmTakeover(_ allow: Bool) {
        guard let request = pendingStart else { return }
        let consent = pendingTakeover
        pendingStart = nil
        pendingTakeover = nil
        requiresTakeover = false
        if allow { begin(request, consent: consent) }
        else if let film = hosted {
            restoreActiveSubtitleSetting(request, from: film)
            startPolling(film, ticket: generation)
            message = L10n.text("Switching videos was canceled.")
        } else {
            phase = .idle
            message = L10n.text("Switching videos was canceled.")
        }
    }

    func offerStreamRestart(_ film: HostedFilm) {
        guard hosted === film, let asset = activeItem, film.id == asset.id else { return }
        let original = film.source.forcedOriginal && !film.source.useAttachedSubtitles
        restartRequest = StartRequest(id: asset.id, remux: !original && asset.wantsRemux, desiredPlaying: true,
                                      forceOriginal: original, samsungCompatibilityCopy: film.isSamsungCompatibilityCopy,
                                      restartingStream: true)
    }

    func restartStream() {
        guard let restartRequest, currentID == restartRequest.id else { return }
        begin(restartRequest)
    }

    func restartFromBeginning() {
        guard canRestartFromBeginning, let id = hosted?.id, id == currentID else { return }
        playFromBeginning(id)
    }

    func playFromBeginning(_ id: UUID) {
        guard canEditLibrary else { return }
        guard let asset = item(id), preparingEpisodeID != id else { return }
        remember(id, in: folderForItem[id] ?? displayedQueue)
        let film = hosted.flatMap { $0.id == id ? $0 : nil }
        let original = film?.source.forcedOriginal == true && film?.source.useAttachedSubtitles == false
        begin(StartRequest(id: id, remux: !original && asset.wantsRemux, desiredPlaying: true, forceOriginal: original,
                           samsungCompatibilityCopy: film?.isSamsungCompatibilityCopy == true, fromBeginning: true))
    }

    func beginPreparation() {
        phase = .preparing
        message = L10n.text("Preparing…")
    }

    func begin(_ request: StartRequest, consent: Takeover? = nil, keepActiveFilm: Bool = false) {
        guard canEditLibrary else { return }
        guard let asset = item(request.id) else { return }
        guard let target = device else {
            cancelNextEpisode()
            waitingStart = request
            currentID = request.id
            position = asset.position
            confirmedPosition = position
            duration = asset.info?.duration ?? 0
            phase = .awaitingDevice
            message = ""
            refreshDevices()
            return
        }
        waitingStart = nil
        let prior = hosted
        let ticket = invalidate()
        loadingRequest = request
        beginPreparation()
        serial(ticket) { [weak self] in
            guard let self else { return }
            defer {
                if generation == ticket {
                    stopWatchingSkip()
                    loadingRequest = nil
                }
            }
            do {
                // Verify the local source before asking to interrupt another TV session.
                guard let source = await assetForReading(request.id) else { throw CancellationError() }
                try checked(ticket)
                guard await FileAccess.canRead(source.url) else {
                    throw PlaybackError(L10n.text("The file “\(asset.title)” is unavailable. In Finder, check that the folder is accessible and the file is still there."))
                }
                try checked(ticket)
                try await verifyTarget(target, ticket: ticket)
                let state = try await UPnP.status(target)
                guard alive(ticket) else { return }
                guard mayLoadNextEpisode(request.nextEpisode, receiver: state) else { return }
                let sameReceiver = consent?.device == target
                if occupied(state), !(hosted.map { $0.device.id == target.id && self.owns(state, $0) } ?? false),
                   !sameReceiver || consent?.uri != state.uri {
                    if request.rejectedStartupRetry { foreignSession(); return }
                    askForTakeover(request, on: target, uri: state.uri, prepared: sameReceiver ? consent?.takePrepared() : nil)
                    return
                }
                try await deploy(request, target: target, ticket: ticket, formerState: state,
                                 consent: sameReceiver ? consent : nil, keepActiveFilm: keepActiveFilm)
                if alive(ticket), nextEpisodeAlreadyPublished(request), !requiresTakeover,
                   phase.playingOrBuffering || phase == .paused,
                   let film = hosted, let i = index(request.id), let info = self[i].info,
                   needsAudioChange(on: film, desired: audioIndex(for: self[i], info: info), info: info) {
                    // A late audio choice now belongs to this running film. A fresh request
                    // preserves the live receiver clock and checks its URI before replacement.
                    loadingRequest = nil
                    restartWithCurrentTracks(i)
                }
            } catch {
                guard alive(ticket) else { return }
                // A dependency can abort without the user cancelling this request.
                // Only a still-pending start needs recovery. Autoplay may already have ended.
                if error is CancellationError {
                    guard phase == .preparing else { return }
                    RuntimeLog.shared.record("playback.interrupted-preparation")
                }
                phase = .failed
                message = Self.failureMessage(error, fallback: L10n.text("Couldn’t start the video. Try again."), event: "playback.start")
                if Self.isFormatRejection(error), let staged = hosted, staged !== prior, staged.id == request.id {
                    RuntimeLog.shared.record("playback.format-rejected")
                    Self.log.error("renderer rejected \(staged.prepared.mediaInfo.videoDescription, privacy: .public), MIME=\(staged.mimeType, privacy: .public)")
                    if retryRejectedFormat(staged, playing: request.desiredPlaying) { return }
                    message += " " + staged.formatDescription
                }
                preparationProgress = nil
                Self.log.error("load failed; alternate container requested: \(request.remux, privacy: .public)")
                if request.rejectedStartupRetry, hosted === prior {
                    hosted?.server.revoke()
                    hosted = nil
                    wantsPlay = false
                } else if let old = hosted, old === prior {
                    restoreActiveSubtitleSetting(request, from: old)
                    if request.changingSubtitles {
                        subtitleSelectionError = (request.id, message)
                        if old.playbackConfirmed { phase = wantsPlay ? .playing : .paused }
                    }
                    if !request.restartingStream { monitorAfterFailure(old, ticket: ticket) }
                } else if let staged = hosted {
                    // A partially accepted load must not trigger reconnect retries on a rejected format.
                    await stopOwned(staged)
                    if alive(ticket) { hosted = nil }
                }
                // A failed load may already have retired the old HTTP resource.
                // Keep the confirmed bookmark and recheck ownership on every retry.
                if alive(ticket), request.restartingStream, currentID == request.id, device == target {
                    restartRequest = request
                }
            }
        }
    }

    func retryRejectedFormat(_ film: HostedFilm, playing: Bool) -> Bool {
        guard canContinueNextEpisode(film.nextEpisode) else { return true }
        guard !film.playbackConfirmed, !film.source.forcedOriginal, !film.isSamsungCompatibilityCopy else { return false }
        if film.allowsAlternateContainer {
            film.allowsAlternateContainer = false
            begin(StartRequest(id: film.id, remux: true, desiredPlaying: playing, rejectedStartupRetry: true,
                               requestedRemuxBeforeRetry: film.source.preparationSettings?.remux, nextEpisode: film.nextEpisode))
            return true
        }
        guard film.allowsSamsungCompatibilityCopy else { return false }
        film.allowsSamsungCompatibilityCopy = false
        begin(StartRequest(id: film.id, remux: false, desiredPlaying: playing, rejectedStartupRetry: true,
                           samsungCompatibilityCopy: true, requestedRemuxBeforeRetry: film.source.preparationSettings?.remux,
                           nextEpisode: film.nextEpisode))
        return true
    }

    func togglePause() {
        switch phase {
        case .playing, .buffering: setPlayback(false)
        case .paused where hosted != nil:
            if let activeItem { startPlayback(of: activeItem) }
        case .reconnecting:
            _ = invalidate()
            waitForDevice(L10n.text("The connection was canceled. Select a TV to continue."))
        default: play(currentID ?? selection)
        }
    }

    func setPlayback(_ play: Bool, resume: StartRequest? = nil) {
        guard let film = hosted else { return }
        if !play || resume == nil { film.startupTime = nil }
        let ticket = invalidate()
        serial(ticket) {
            do {
                let actual = try await UPnP.status(film.device)
                try self.checked(ticket)
                guard self.owns(actual, film) else {
                    if actual.uri == nil && !actual.transportIsIdle {
                        self.message = L10n.text("The TV has yet to report which video is open. Try again in a few seconds.")
                        self.startPolling(film, ticket: ticket)
                        return
                    }
                    if let resume { self.begin(resume) }
                    else { self.foreignSession() }
                    return
                }
                if play && actual.state == "STOPPED" {
                    if var resume, let asset = self.item(film.id), let info = asset.info,
                       !film.source.forcedOriginal || film.deferredAudioChange,
                       self.needsAudioChange(on: film, desired: self.audioIndex(for: asset, info: info), info: info) {
                        resume.preserveLiveState = true
                        resume.explicitResume = true
                        resume.samsungCompatibilityCopy = film.isSamsungCompatibilityCopy
                        self.begin(resume)
                        return
                    }
                    let rewind = resume?.resumeRewind ?? .exact
                    let target = max(0, self.confirmedPosition - Double(rewind.rawValue))
                    try await self.startLoaded(film, resume: target, playing: true, ticket: ticket,
                                               verifyStartPosition: target != self.confirmedPosition)
                    return
                }
                if play {
                    if actual.state != "PLAYING" && actual.state != "TRANSITIONING" {
                        try await self.verifyTarget(film.device, ticket: ticket)
                        try await UPnP.play(film.device)
                    }
                } else {
                    try await self.verifyTarget(film.device, ticket: ticket)
                    try await UPnP.pause(film.device)
                }
                try self.checked(ticket)
                self.wantsPlay = play
                self.recordReceiverClock(actual, for: film)
                self.phase = play ? (actual.state == "TRANSITIONING" ? .buffering : .playing) : .paused
                if !play { self.checkpointProgress() }
                self.message = resume != nil && actual.state == "PLAYING" ? L10n.text("This video is already playing on the TV.") : ""
                self.scheduleSave()
                self.startPolling(film, ticket: ticket)
            } catch {
                if self.alive(ticket) {
                    self.message = Self.failureMessage(error, fallback: L10n.text("Couldn’t complete the command. Check the connection to the TV."), event: "tv.command")
                    self.monitorAfterFailure(film, ticket: ticket)
                }
            }
        }
    }

    func seek(_ seconds: Double) {
        guard let film = hosted, (phase.playingOrBuffering || phase == .paused), seconds.isFinite else { return }
        seek(film, seconds: seconds, relativeToPlayback: false)
    }

    func rewindTenSeconds() {
        guard canSeek, let film = hosted else { return }
        seek(film, seconds: -10, relativeToPlayback: true)
    }

    func returnToPositionBeforeRemoteRewind() {
        guard canSeek, let positionBeforeRemoteRewind else { return }
        seek(positionBeforeRemoteRewind)
    }

    private func seek(_ film: HostedFilm, seconds: Double, relativeToPlayback: Bool) {
        film.startupTime = nil
        let ticket = invalidate()
        serial(ticket) {
            do {
                let actual = try await self.ownedStatus(film, ticket: ticket)
                let requested = relativeToPlayback ? (self.recordReceiverClock(actual, for: film) ?? self.confirmedPosition) + seconds : seconds
                let targetTime = max(0, self.duration > 0 ? min(requested, max(0, self.duration - 0.1)) : requested)
                let playing = actual.state == "PLAYING" || (actual.state == "TRANSITIONING" && self.wantsPlay)
                let result = try await self.seekOwned(film, to: targetTime, state: actual, playing: playing, ticket: ticket)
                try self.checked(ticket)
                self.positionBeforeRemoteRewind = nil
                self.phase = result.playing ? .playing : .paused
                self.wantsPlay = result.playing
                self.message = result.film.prepared.subtitleNotice ?? ""
                self.confirmSubtitleUpdate(result.film)
                self.checkpointProgress()
                self.scheduleSave()
                self.startPolling(result.film, ticket: ticket)
            } catch {
                guard self.alive(ticket) else { return }
                self.message = Self.failureMessage(error, fallback: L10n.text("Couldn’t skip to that position. Try again."), event: "playback.seek")
                if self.hosted === film {
                    self.phase = self.wantsPlay ? .playing : .paused
                    self.startPolling(film, ticket: ticket)
                } else if let staged = self.hosted {
                    self.phase = .failed
                    self.wantsPlay = false
                    await self.stopOwned(staged)
                    if self.alive(ticket) { self.hosted = nil }
                }
            }
        }
    }

    private func adjacentItem(_ delta: Int) -> QueueItem? {
        // The TV can still be playing A while the transport bar already shows B.
        guard let i = index(preparingEpisodeID ?? currentID ?? selection), let queue = queues[i.queue],
              queue.indices.contains(i.row + delta) else { return nil }
        return queue[i.row + delta]
    }

    func canSkip(_ delta: Int) -> Bool {
        canEditLibrary && phase != .reconnecting && !requiresTakeover && adjacentItem(delta) != nil
    }

    func skip(_ delta: Int) {
        guard canSkip(delta), let next = adjacentItem(delta) else { return }
        play(next.id)
        if phase == .preparing, loadingRequest?.id == next.id { watchSkip(ticket: generation) }
    }

    func watchSkip(ticket: Int) {
        stopWatchingSkip()
        let timeout = skipPreparationTimeout
        skipDeadline = Task { [weak self] in
            do { try await Task.sleep(for: timeout) }
            catch { return }
            guard let self, self.alive(ticket), self.phase == .preparing, self.loadingRequest != nil else { return }
            RuntimeLog.shared.record("playback.skip.timeout")
            self.cancelPendingPlayback()
            self.message = L10n.text("The operation timed out. Try opening the file again.")
        }
    }

    func stopWatchingSkip() {
        skipDeadline?.cancel()
        skipDeadline = nil
    }

    func monitorAfterFailure(_ film: HostedFilm, ticket: Int) {
        guard film.id == currentID, !canRestartFromBeginning else { return }
        startPolling(film, ticket: ticket)
    }
}
