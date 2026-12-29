import Foundation

extension PlayerStore {
    func mediaRouteAvailable(for film: HostedFilm, to receiver: RendererDevice) async throws -> Bool {
        // A preferred interface change need not break an existing HTTP stream.
        if film.server.hasRecentMediaTransfer(at: film.url, within: 5) { return true }
        guard let host = receiver.controlURL.host else { return false }
        return try await film.server.isReachable(at: film.url, from: host)
    }

    private func observeAgain(_ film: HostedFilm, on target: RendererDevice, buffering: Bool, ticket: Int) {
        expiry?.cancel()
        film.update(device: target, url: film.url)
        phase = wantsPlay ? (buffering ? .buffering : .playing) : .paused
        message = ""
        startPolling(film, ticket: ticket)
    }

    func startRecovery(_ film: HostedFilm, ticket: Int) {
        guard alive(ticket) else { return }
        film.startupTime = nil
        position = confirmedPosition
        phase = .reconnecting
        message = L10n.text("Reconnecting…")
        expiry?.cancel()
        expiry = Task {
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            // Losing SOAP replies alone must not revoke a URL still carrying video.
            while alive(ticket), phase == .reconnecting,
                  film.server.hasRecentMediaTransfer(at: film.url, within: 30) {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
            guard alive(ticket), phase == .reconnecting else { return }
            _ = invalidate()
            RuntimeLog.shared.record("tv.reconnect.timeout")
            waitForDevice(L10n.text("The connection to the TV was lost. Select a TV to continue."))
        }
        recovery = Task {
            var target = device ?? film.device
            let receiverID = film.device.id
            var nextSearch = ProcessInfo.processInfo.systemUptime + 1
            while alive(ticket) {
                let now = ProcessInfo.processInfo.systemUptime
                var discoveredTarget: RendererDevice?
                if now >= nextSearch {
                    let discovered = try? await UPnP.discover()
                    discoveredTarget = discovered?.first { $0.id == receiverID }
                    nextSearch = ProcessInfo.processInfo.systemUptime + 6
                    guard alive(ticket) else { return }
                }
                do {
                    let described = try await UPnP.device(at: (discoveredTarget ?? target).location)
                    try checked(ticket)
                    guard described.id == receiverID else {
                        if device?.location == described.location { device = nil }
                        throw PlaybackError(L10n.text("A different TV is responding at the previous address."))
                    }
                    target = described
                    if device != target { device = target }
                    if lastDeviceLocation != target.location {
                        lastDeviceLocation = target.location
                        scheduleSave()
                    }
                    let state = try await UPnP.status(target)
                    try checked(ticket)
                    if wantsPlay, reportsEnd(state, of: film) {
                        finish(film)
                        return
                    }
                    if owns(state, film) {
                        recordReceiverClock(state, for: film)
                        if state.state == "PLAYING" { wantsPlay = true }
                        if state.state == "PAUSED_PLAYBACK" { wantsPlay = false }
                        let available = try await mediaRouteAvailable(for: film, to: target)
                        try checked(ticket)
                        if available {
                            observeAgain(film, on: target, buffering: state.state == "TRANSITIONING", ticket: ticket)
                            return
                        }
                    }
                    if !owns(state, film) {
                        if state.uri != nil { foreignSession(); return }
                        if !state.transportIsIdle {
                            let available = try await mediaRouteAvailable(for: film, to: target)
                            try checked(ticket)
                            if available {
                                observeAgain(film, on: target, buffering: true, ticket: ticket)
                                return
                            }
                            throw PlaybackError(L10n.text("The TV has yet to report which video is open."))
                        }
                    }
                    guard let active = activeItem else { return }
                    if applyPendingSubtitles(to: film, playing: wantsPlay, preserveLiveState: occupied(state)) { return }
                    let wasPlaying = wantsPlay
                    serial(ticket) {
                        do {
                            // Reuse the prepared file for reconnection; only the LAN URL needs rebinding.
                            guard let host = target.controlURL.host else { throw PlaybackError(L10n.text("The TV’s network address is unavailable.")) }
                            // Stage the new listener separately. A failed publication or a
                            // disappearing TrackURI must not invalidate the old URL.
                            let replacement = FileServer()
                            let url = try await replacement.publish(file: film.prepared.url, mimeType: film.mimeType, rendererHost: host, duration: film.windowDuration)
                            try self.checked(ticket)
                            let check = try await UPnP.status(target)
                            try self.checked(ticket)
                            if self.wantsPlay, self.reportsEnd(check, of: film) {
                                self.finish(film)
                                return
                            }
                            if !self.owns(check, film) {
                                if check.uri != nil { self.foreignSession(); return }
                                if !check.transportIsIdle {
                                    self.observeAgain(film, on: target, buffering: true, ticket: ticket)
                                    return
                                }
                            }
                            // The receiver is identified. Restoring its seek position
                            // may require a local media operation beyond the network timeout.
                            self.expiry?.cancel()
                            var desiredPlaying = wasPlaying
                            if self.owns(check, film), self.occupied(check) {
                                self.recordReceiverClock(check, for: film)
                                if check.state == "PAUSED_PLAYBACK" { desiredPlaying = false }
                                if check.state == "PLAYING" { desiredPlaying = true }
                                try await self.verifyTarget(target, ticket: ticket)
                                try await UPnP.stop(target)
                                try self.checked(ticket)
                            }
                            let previousURL = film.url
                            film.update(device: target, url: url, server: replacement)
                            try await self.verifyTarget(target, ticket: ticket)
                            try await UPnP.load(target, url: url, title: active.title, mime: film.mimeType, duration: film.windowDuration, byteCount: film.byteCount, timeSeek: replacement.supportsTimeSeek)
                            try self.checked(ticket)
                            film.didReplaceResource(at: previousURL)
                            let resume = film.pendingResumePosition ?? self.confirmedPosition
                            try await self.startLoaded(film, resume: resume, playing: desiredPlaying, ticket: ticket)
                        } catch {
                            guard self.alive(ticket) else { return }
                            if film.server.hasRecentMediaTransfer(at: film.url, within: 5) {
                                self.observeAgain(film, on: target, buffering: true, ticket: ticket)
                                return
                            }
                            _ = self.invalidate()
                            self.waitForDevice(Self.failureMessage(error, fallback: L10n.text("Couldn’t reconnect to the TV."), event: "tv.reconnect"))
                        }
                    }
                    return
                } catch {
                    guard alive(ticket) else { return }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        }
    }
}
