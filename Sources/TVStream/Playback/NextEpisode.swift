import Foundation

/// A countdown keeps the previous playback metadata without retaining its media or HTTP server.
struct NextEpisode: Equatable {
    static let delay: TimeInterval = 10
    let previousID: UUID
    let nextID: UUID
    let queue: UUID
    let receiverID: String
    let previousURL: URL
    let previousDuration: Double
    var withEndStatusError = false
    let countdownStart = Date()

    func receiverAllowsLoad(_ state: RendererStatus, attemptedURL: URL? = nil) -> Bool {
        state.transportIsIdle && (state.uri == nil || state.uri == previousURL || state.uri == attemptedURL)
    }

    func acceptsTransportStatus(_ state: RendererStatus, attemptedURL: URL?) -> Bool {
        !state.playbackError || (withEndStatusError && state.uri == previousURL)
            || (attemptedURL != nil && state.uri == attemptedURL)
    }
}

extension PlayerStore {
    func scheduleNextEpisode(_ next: NextEpisode) {
        guard !devicePickerVisible else { return }
        switch nextEpisodeMode(in: next.queue) {
        case .stop: return
        case .immediately: startNextEpisode(next)
        case .afterCountdown:
            nextEpisodeCountdown = next
            nextEpisodeTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(NextEpisode.delay)) }
                catch { return }
                self?.playNextEpisodeNow()
            }
        }
    }

    func cancelNextEpisode() {
        nextEpisodeTask?.cancel()
        nextEpisodeTask = nil
        if nextEpisodeCountdown != nil { nextEpisodeCountdown = nil }
    }

    func updateNextEpisodeMode() {
        guard let next = nextEpisodeCountdown else { return }
        switch nextEpisodeMode(in: next.queue) {
        case .stop: cancelNextEpisode()
        case .immediately: playNextEpisodeNow()
        case .afterCountdown: break
        }
    }

    func playNextEpisodeNow() {
        guard let next = nextEpisodeCountdown else { return }
        cancelNextEpisode()
        startNextEpisode(next)
    }

    func validateNextEpisodeCountdown() {
        if let next = nextEpisodeCountdown, !isNextEpisode(next) { cancelNextEpisode() }
    }

    private func isNextEpisode(_ next: NextEpisode) -> Bool {
        guard !shuttingDown, currentID == next.previousID || stagedNextEpisode(next) != nil,
              device?.id == next.receiverID,
              !unavailableFolders.contains(next.queue), nextEpisodeMode(in: next.queue) != .stop,
              let previous = index(next.previousID), previous.queue == next.queue,
              let rows = queues[next.queue], rows[previous.row].watched else { return false }
        return rows.dropFirst(previous.row + 1).first { !$0.watched }?.id == next.nextID
    }

    private func startNextEpisode(_ next: NextEpisode) {
        guard phase == .ended, isNextEpisode(next), let asset = item(next.nextID) else { return }
        begin(StartRequest(id: asset.id, remux: asset.wantsRemux, desiredPlaying: true, nextEpisode: next))
    }

    private func stagedNextEpisode(_ next: NextEpisode) -> HostedFilm? {
        guard let film = hosted, currentID == next.nextID, film.id == next.nextID,
              film.nextEpisode == next, !film.playbackConfirmed else { return nil }
        return film
    }

    func canContinueNextEpisode(_ next: NextEpisode?) -> Bool {
        guard let next else { return true }
        guard isNextEpisode(next) else { abandonNextEpisode(next); return false }
        return true
    }

    private func abandonNextEpisode(_ next: NextEpisode) {
        if let staged = stagedNextEpisode(next) {
            staged.server.revoke()
            hosted = nil
            currentID = item(next.previousID)?.id
            confirmedPosition = 0
            duration = next.previousDuration
            position = duration
            wantsPlay = false
            delivery = ""
            let ticket = generation
            serial(ticket) {
                guard let state = try? await UPnP.status(staged.device), self.alive(ticket),
                      self.owns(state, staged), self.occupied(state) else { return }
                // A failed Load can still start decoding. Stop only the exact attempted URI.
                guard (try? await self.verifyTarget(staged.device, ticket: ticket)) != nil else { return }
                try? await UPnP.stop(staged.device)
            }
        }
        phase = .ended
        preparationProgress = nil
        message = L10n.text("Autoplay of the next episode was canceled.")
    }

    /// A remote control can start another programme, even with the old URI, during the delay or preparation.
    func mayLoadNextEpisode(_ next: NextEpisode?, receiver: RendererStatus) -> Bool {
        guard let next else { return true }
        guard canContinueNextEpisode(next) else { return false }
        let attempted = stagedNextEpisode(next)?.url
        guard next.receiverAllowsLoad(receiver, attemptedURL: attempted),
              next.acceptsTransportStatus(receiver, attemptedURL: attempted) else { abandonNextEpisode(next); return false }
        return true
    }

    func cancelNextEpisode(affectedBy ids: Set<UUID>) {
        if let next = nextEpisodeCountdown, ids.contains(next.previousID) || ids.contains(next.nextID) {
            cancelNextEpisode()
        }
    }
}
