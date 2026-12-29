import Combine
import Foundation
import SwiftUI
import OSLog

enum PlaybackPhase: String {
    case idle, preparing, playing, buffering, paused, reconnecting, awaitingDevice, ended, failed

    var playingOrBuffering: Bool { self == .playing || self == .buffering }
    var defersListDurations: Bool { self == .preparing || self == .buffering }
}

/// Receiver time is read by a few controls, independently of library and transport state.
@MainActor
final class PlaybackClock: ObservableObject {
    @Published fileprivate(set) var position: Double = 0
}

@MainActor
final class PlayerStore: ObservableObject {
    nonisolated static let rootQueue = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    @Published var folders: [SeriesFolder] = []
    @Published var folderPlaybackSettings: [UUID: FolderPlaybackSettings] = [:]
    @Published var selectedFolderID: UUID?
    // @Published's get/set path copies the entire season when a single duration
    // arrives. Notify before yielding storage so Swift can mutate unique arrays
    // in place, while real snapshots still get normal copy-on-write isolation.
    private var queueStorage: [UUID: [QueueItem]] = [:]
    var queues: [UUID: [QueueItem]] {
        get { queueStorage }
        _modify {
            objectWillChange.send()
            defer { validateNextEpisodeCountdown() }
            queueRevision &+= 1
            yield &queueStorage
        }
    }
    @Published var unavailableFolders: Set<UUID> = [] {
        didSet {
            validateNextEpisodeCountdown()
            if oldValue.contains(displayedQueue) != unavailableFolders.contains(displayedQueue) {
                failedProbeIDs.removeAll()
                updateMetadataRequests()
            }
        }
    }
    var folderForItem: [UUID: UUID] = [:]
    var lastKnownRow: [UUID: Int] = [:]
    var savedSelections: [UUID: UUID] = [:]
    @Published var resumeItems: [UUID: UUID] = [:]
    var completedSeries: [UUID: SeriesCompletion] = [:]
    @Published var relocationQuestion: FolderRelocationQuestion?
    var relocationProbe: SeriesDirectoryMonitor?
    var relocationToken: UUID?
    var linkedMoves = LinkedMoveHistory()
    var linkedByIdentity: [String: Set<UUID>] = [:]
    var indexedRoots = Set<UUID>()
    var trackRevisions: [UUID: Int] = [:]
    var trackCache: [UUID: CachedTracks] = [:]
    @Published var libraryColumnVisibility = "all" {
        didSet { if oldValue != libraryColumnVisibility { scheduleSave() } }
    }
    @Published var collapsedFolderIDs: Set<UUID> = [] {
        didSet { if oldValue != collapsedFolderIDs { scheduleSave() } }
    }
    var monitors: [UUID: SeriesDirectoryMonitor] = [:]
    var manualFileMonitor: ManualFileMonitor?

    var displayedQueue: UUID { selectedFolderID ?? Self.rootQueue }
    var items: [QueueItem] { queues[displayedQueue] ?? [] }
    var selectedFolder: SeriesFolder? { folders.first { $0.id == selectedFolderID } }

    // Only changes to visible row content invalidate the native table. The playback
    // clock and saved positions update much more frequently than the queue.
    var queueDisplayRevision = 0
    var queueMetadataRevision = 0
    @Published private var storedSelection: UUID?
    var selection: UUID? {
        get { storedSelection }
        set {
            guard restoring || canEditLibrary, newValue != storedSelection else { return }
            storedSelection = newValue
            savedSelections[displayedQueue] = newValue
            guard !restoring else { return }
            selectedProbeError = nil
            if let newValue { failedProbeIDs.remove(newValue) }
            updateMetadataRequests()
            scheduleSave()
        }
    }
    @Published var currentID: UUID?
    @Published var devices: [RendererDevice] = []
    @Published var device: RendererDevice?
    @Published var discovering = false
    private let streamingActivity = CurrentValueSubject<NSObjectProtocol?, Never>(nil)
    var streamingWork: AnyPublisher<Bool, Never> {
        streamingActivity.map { $0 != nil }.eraseToAnyPublisher()
    }
    @Published var phase: PlaybackPhase = .idle {
        didSet {
            if phase != oldValue {
                if phase != .playing { positionSampleTime = nil }
                if phase.defersListDurations != oldValue.defersListDurations { updateMetadataRequests() }
                // A TV can keep reading the film while its control channel reconnects.
                if phase != .reconnecting { setStreamingActivity(phase.playingOrBuffering || phase == .preparing) }
                Self.log.info("phase \(oldValue.rawValue, privacy: .public) → \(self.phase.rawValue, privacy: .public)")
            }
        }
    }
    @Published var message = ""
    @Published var subtitleSelectionError: (episode: UUID, text: String)?
    var subtitleChecks: [UUID: Task<Void, Never>] = [:]
    let playbackClock = PlaybackClock()
    var position: Double {
        get { playbackClock.position }
        set {
            if playbackClock.position != newValue { playbackClock.position = newValue }
        }
    }

    @Published var duration: Double = 0
    @Published var delivery = ""
    @Published var preparationProgress: Double?
    @Published var canCancelPreparation = false
    var preparingResumeSeek = false
    @Published var requiresTakeover = false
    @Published var canRestartFromBeginning = false
    @Published var restartRequest: StartRequest?
    var canRestartStream: Bool { restartRequest != nil }
    var playbackUptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    @Published var positionBeforeRemoteRewind: Double?
    @Published var nextEpisodeCountdown: NextEpisode?
    var nextEpisodeTask: Task<Void, Never>?
    @Published private var storedPreferences = PlaybackPreferences()
    var preferences: PlaybackPreferences {
        get { storedPreferences }
        set {
            guard restoring || canEditLibrary, newValue != storedPreferences else { return }
            let previous = storedPreferences
            storedPreferences = newValue
            guard !restoring else { return }
            if newValue.subtitleLanguage != previous.subtitleLanguage { subtitleLanguagePreferenceChanged() }
            if newValue.nextEpisode != previous.nextEpisode { updateNextEpisodeMode() }
            scheduleSave()
        }
    }

    var keepAwakeMode: AnyPublisher<KeepAwakeMode, Never> {
        $storedPreferences.map(\.keepAwake).removeDuplicates().eraseToAnyPublisher()
    }

    // Interpolate only for a visible transport view. Persistence always uses the receiver's clock.
    func displayPosition(at date: Date) -> Double {
        guard phase == .playing, let sample = positionSampleTime else { return position }
        let estimate = position + min(positionSampleInterval, max(0, date.timeIntervalSince(sample)))
        return duration > 0 ? min(duration, estimate) : estimate
    }

    var isBusy: Bool { phase == .preparing || phase == .reconnecting }
    var selectedItem: QueueItem? { item(selection) }
    var activeItem: QueueItem? { item(currentID) }
    var displayedPlaybackID: UUID? {
        guard !requiresTakeover, phase.playingOrBuffering || phase == .paused, hosted?.id == currentID else { return nil }
        return hosted?.id
    }
    var canSeek: Bool { displayedPlaybackID != nil && duration.isFinite && duration > 0 }
    var selectedAudio: Int? { selectedItem?.audioIndex }
    var audioChoices: [AudioChoice] {
        (selectedItem?.info?.audioTracks ?? []).map { track in
            AudioChoice(id: track.index, title: track.label)
        }
    }

    static let log = Logger(subsystem: "local.lumacast.player", category: "playback")

    struct StartRequest {
        let id: UUID
        let remux: Bool
        let desiredPlaying: Bool
        var rejectedStartupRetry = false
        var forceOriginal = false
        var preserveLiveState = false
        var explicitResume = false
        var samsungCompatibilityCopy = false
        var changingSubtitles = false
        var restartingStream = false
        var fromBeginning = false
        // An automatic retry can change its container while preserving the original Play choice.
        var requestedRemuxBeforeRetry: Bool?
        var resumeRewind: ResumeRewind = .exact
        var nextEpisode: NextEpisode?
    }
    var generation = 0
    var commandTail: Task<Void, Never>?
    var commandJob: Task<Void, Never>?
    var skipPreparationTimeout: Duration = .seconds(90)
    var skipDeadline: Task<Void, Never>?
    var polling: Task<Void, Never>?
    var recovery: Task<Void, Never>?
    var expiry: Task<Void, Never>?
    var discoveryID: UUID?
    var discovery: Task<Void, Never>?
    var nextDiscovery: Task<Void, Never>?
    var devicePickerVisible = false
    var pickerOwnsDiscovery = false
    var capabilitiesRequest: Task<Void, Never>?
    var positionSampleTime: Date?
    var positionSampleInterval: TimeInterval = 1
    var probes: Task<Void, Never>?
    var saveJob: Task<Void, Never>?
    var pendingProbes: ArraySlice<UUID> = []
    var visibleProbeIDs: [UUID] = []
    var settlingViewport: Task<Void, Never>?
    var failedProbeIDs: Set<UUID> = []
    @Published var selectedProbeError: (id: UUID, reason: String)?
    @Published var importReport: QueueImporter.Report?
    @Published var partialListings: [UUID: PartialListing] = [:]
    var latestImportID: UUID?
    var failedLinkURL: URL?
    var finderLookup: Task<Void, Never>?
    var finderIndex: FinderIndex?
    var queueRevision = 0
    var activeProbe: UUID?
    var activeProbeReadsDetails = false
    var probeGeneration = 0
    var imports: [UUID: (queue: UUID, work: Task<Void, Never>)] = [:]
    var latestFinderOpen: UUID?
    var pendingFinderOpen: (files: [URL], directories: [URL])?
    var loadingRequest: StartRequest?
    var pendingTakeover: Takeover?
    var pendingStart: StartRequest?
    var waitingStart: StartRequest?
    var hosted: HostedFilm? {
        didSet {
            if oldValue !== hosted, positionBeforeRemoteRewind != nil { positionBeforeRemoteRewind = nil }
        }
    }
    let recentPreparation = RecentPreparation()
    var lastDeviceLocation: SSDPLocation?
    var lastDeviceID: String?
    var confirmedPosition: Double = 0
    var wantsPlay = false
    var lastSave = Date.distantPast
    var libraryRevision: UUID?
    var needsSnapshot = false
    var shuttingDown = false
    @Published var restoring = true
    // A temporary writer lock still allows local edits. Recovery and future
    // formats expose a preview only, including through scene commands.
    var canEditLibrary: Bool {
        !restoring && !shuttingDown && !persistence.inUseByAnotherInstance &&
            !persistence.recoveryPending && !persistence.incompatible
    }
    @Published var libraryWarning: String?
    var restoreTask: Task<Void, Never>?
    var saveSequence = 0
    var recoverySaving = false
    var lastSaveFailed = false
    var protocolLists: [String: String] = [:]
    let persistence: LibraryPersistence

    init(libraryURL: URL? = nil, restoreInBackground: Bool = false,
         beforeLibraryWrite: LibraryPersistence.WriteCheck? = nil) {
        persistence = LibraryPersistence(url: libraryURL, beforeWrite: beforeLibraryWrite)
        linkedMoves.didExpire = { [weak self] ids in
            guard let self else { return }
            persistence.forgetHistory(ids)
            scheduleSave()
        }
        if restoreInBackground && !persistence.inUseByAnotherInstance {
            restoreTask = Task { [weak self, persistence] in
                let result = await Task.detached(priority: .userInitiated) { Self.loadLibrary(persistence) }.value
                guard let self, !shuttingDown else { return }
                finishRestoring(result)
            }
        } else {
            finishRestoring(Self.loadLibrary(persistence))
        }
    }

    private func finishRestoring(_ loaded: RestoredLibrary) {
        let cleanOldHistory = restore(loaded)
        restoring = false
        restoreTask = nil
        guard !persistence.recoveryPending, !persistence.incompatible else {
            // Merely previewing a read-only document creates no unsaved user edits.
            needsSnapshot = false
            return
        }
        startLibraryObservers(cleanOldHistory: cleanOldHistory)
        resumeFinderOpen()
    }

    func startLibraryObservers(cleanOldHistory: Bool) {
        updateManualFileMonitoring()
        if cleanOldHistory, persistence.canSave { scheduleSave() }
        if let selection { requestMetadata(for: selection) }
        for folder in folders { startMonitoring(folder) }
        if lastDeviceID != nil { refreshDevices() }
    }

    func alive(_ ticket: Int) -> Bool { generation == ticket && !shuttingDown && !Task.isCancelled }

    func invalidate() -> Int {
        generation += 1
        cancelNextEpisode()
        stopWatchingSkip()
        commandJob?.cancel()
        polling?.cancel()
        positionSampleTime = nil
        recovery?.cancel()
        expiry?.cancel()
        loadingRequest = nil
        pendingStart = nil
        pendingTakeover = nil
        requiresTakeover = false
        canRestartFromBeginning = false
        restartRequest = nil
        preparationProgress = nil
        canCancelPreparation = false
        preparingResumeSeek = false
        return generation
    }

    // Keep writes to a renderer in order even if an earlier HTTP request ignores cancellation.
    func serial(_ ticket: Int, _ body: @escaping @MainActor () async -> Void) {
        let previous = commandTail
        let next = Task {
            await previous?.value
            guard alive(ticket) else { return }
            await body()
        }
        commandTail = next
        commandJob = next
    }

    @discardableResult
    func stopOwned(_ old: HostedFilm, creditEnding: Bool = false,
                   firstClock: (queue: UUID, previous: UUID?, watched: Bool)? = nil) async -> Bool {
        guard let state = try? await UPnP.status(old.device), owns(state, old) else { return false }
        if state.state != "STOPPED" {
            if !shuttingDown, !old.awaitingResumeSeek, let queue = folderForItem[old.id],
               let asset = item(old.id), let time = old.confirmedReportedTime(state, replacing: asset.position) {
                if let firstClock, firstClock.queue == queue, firstClock.previous == resumeItems[queue],
                   firstClock.watched == asset.watched, (state.position ?? 0) > 0 {
                    // Stop can receive the first positive clock before the poller has run.
                    objectWillChange.send()
                    asset.position = time
                    old.playbackConfirmed = true
                    commitResume(for: old.id)
                } else if old.playbackConfirmed, resumeItems[queue] == old.id, time != asset.position {
                    objectWillChange.send()
                    asset.position = time
                    persist()
                }
            }
            do {
                try await verifyTarget(old.device)
                try await UPnP.stop(old.device)
            }
            catch { return false }
        }
        guard creditEnding, !shuttingDown, old.isInWatchedEnding(state),
              let queue = folderForItem[old.id], resumeItems[queue] == old.id else { return false }
        completeEpisode(old.id)
        persist()
        return true
    }

    func endSession(clearID: Bool, userStopped: Bool = false) {
        let stoppedActiveFilm = userStopped && !requiresTakeover && (phase.playingOrBuffering || phase == .paused)
        let creditEnding = stoppedActiveFilm && preferences.watchedRule == .lastTwoMinutes
        let ticket = invalidate()
        let old = hosted
        hosted = nil
        if let old {
            // Withdrawing the local stream must not wait for a queued command
            // or an unreachable TV. The final status check still uses its URI.
            old.server.revoke()
            var firstClock: (queue: UUID, previous: UUID?, watched: Bool)?
            if stoppedActiveFilm, old.id == currentID, !old.playbackConfirmed,
               let queue = folderForItem[old.id], let asset = item(old.id) {
                firstClock = (queue, resumeItems[queue], asset.watched)
            }
            let prior = commandTail
            let stop = Task {
                await prior?.value
                if await stopOwned(old, creditEnding: creditEnding, firstClock: firstClock), generation == ticket {
                    message = L10n.text("Marked as watched.")
                }
            }
            commandTail = stop
        }
        if clearID { currentID = nil; duration = 0; confirmedPosition = 0; position = 0 }
        phase = currentID == nil ? .idle : .paused
        wantsPlay = false
        delivery = ""
        scheduleSave()
    }

    struct PlaybackError: LocalizedError {
        let detail: String
        init(_ detail: String) { self.detail = detail }
        var errorDescription: String? { detail }
    }

    static func logPlaybackError(_ error: Error, event: StaticString, file: StaticString = #fileID, line: UInt = #line) {
        let renderer = error as? RendererError
        guard !(error is CancellationError), (error as? URLError)?.code != .cancelled,
              renderer?.isCancellation != true else { return }
        let code = renderer?.diagnosticCode ?? (error as NSError).code
        RuntimeLog.shared.record(event, code: code, file: file, line: line)
    }

    static func failureMessage(_ error: Error, fallback: String, event: StaticString = "playback.failure",
                               file: StaticString = #fileID, line: UInt = #line) -> String {
        logPlaybackError(error, event: event, file: file, line: line)
        Self.log.error("\(fallback, privacy: .public) \(String(reflecting: error), privacy: .private)")
        guard let detail = (error as? LocalizedError)?.errorDescription, !detail.isEmpty else { return fallback }
        return detail
    }

    private func setStreamingActivity(_ active: Bool) {
        if active && !shuttingDown {
            guard streamingActivity.value == nil else { return }
            // Keep the transfer responsive. The app's sleep preference controls the separate power assertions.
            streamingActivity.value = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                reason: L10n.text("LumaCast streaming video to the TV"))
        } else if let activity = streamingActivity.value {
            ProcessInfo.processInfo.endActivity(activity)
            streamingActivity.value = nil
        }
    }

    func owns(_ state: RendererStatus, _ film: HostedFilm) -> Bool {
        guard let uri = state.uri else { return false }
        return uri.absoluteString == film.url.absoluteString ||
               (uri.host == film.url.host && uri.port == film.url.port && uri.path == film.url.path && uri.query == film.url.query)
    }

    func occupied(_ state: RendererStatus) -> Bool {
        ["PLAYING","PAUSED_PLAYBACK","TRANSITIONING","RECORDING","PAUSED_RECORDING"].contains(state.state)
    }

    static func isFormatRejection(_ error: Error) -> Bool {
        guard case let RendererError.soap(code, detail) = error else { return false }
        return [704, 714, 716].contains(code) || detail.localizedCaseInsensitiveContains("mime")
    }

    func checked(_ ticket: Int) throws {
        if !alive(ticket) { throw CancellationError() }
    }

    func shutdown(discardChanges: Bool = false) {
        guard !shuttingDown else { return }
        shuttingDown = true
        setStreamingActivity(false)
        for check in subtitleChecks.values { check.cancel() }
        subtitleChecks.removeAll()
        finderLookup?.cancel()
        for job in imports.values { job.work.cancel() }
        imports.removeAll()
        capabilitiesRequest?.cancel()
        cancelRelocation()
        linkedMoves.stop()
        for monitor in monitors.values { monitor.stop() }
        monitors.removeAll()
        manualFileMonitor?.stop()
        manualFileMonitor = nil
        _ = invalidate()
        discovery?.cancel()
        nextDiscovery?.cancel()
        cancelMetadataRequests()
        saveJob?.cancel()
        hosted?.server.stop()
        hosted = nil
        recentPreparation.clear()
        if needsSnapshot && !discardChanges { persist() }
        if let restoreTask {
            Task { [persistence] in
                await restoreTask.value
                persistence.finishAndUnlock()
            }
        } else {
            persistence.finishAndUnlock()
        }
    }
}
