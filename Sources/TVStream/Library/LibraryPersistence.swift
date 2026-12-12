import Darwin
import Foundation
import OSLog

struct SavedItem: Codable {
    var folderID: UUID?
    var fileID: String?
    var modificationStamp: String?
    let id: UUID
    let url: URL
    let bookmark: Data?
    let position: Double
    let audioIndex: Int?
    let wantsRemux: Bool?
    let externalSubtitle: SubtitleAttachment?
    let subtitlesEnabled: Bool?
    var subtitleIndex: Int?
    var explicitAutomaticAudio: Bool?
    var watched: Bool?
}

struct LibraryState: Codable {
    var formatVersion: Int? = 1
    var folders: [SeriesFolder]?
    var selectedFolderID: UUID?
    var savedSelections: [UUID: UUID]?
    var folderPlaybackSettings: [UUID: FolderPlaybackSettings]?
    var completedSeries: [UUID: SeriesCompletion]?
    var recentLinkedMoves: [LinkedMove]?
    var recentLinkedArrivals: [LinkedArrival]?
    var resumes: [UUID: FolderResume]?
    var collapsedFolderIDs: Set<UUID>?
    var libraryColumnVisibility: String?
    var revision: UUID?
    var items: [SavedItem]
    var selection: UUID?
    let deviceDescriptionURL: URL?
    var deviceAdvertisedHost: String?
    let deviceID: String?
    let autoNext: Bool
    var preferences: PlaybackPreferences?

    // The original unversioned format included obsolete video preferences.
    // Codable already discarded unknown fields, including those inside move records.
    mutating func migrateIfNeeded() -> Bool {
        guard formatVersion == nil else { return false }
        formatVersion = 1
        folderPlaybackSettings = folderPlaybackSettings?.filter { $0.value != .init() }
        if folderPlaybackSettings?.isEmpty == true { folderPlaybackSettings = nil }
        return true
    }
}

private struct PlaybackCheckpoint: Codable {
    var folderID: UUID?
    let revision: UUID
    let itemID: UUID
    let seconds: Double
}

// Snapshots and tiny position checkpoints share one serial writer. All encoding
// and atomic filesystem writes happen off the UI thread in submission order.
final class LibraryPersistence {
    private static let log = Logger(subsystem: "local.lumacast.player", category: "library")
    private let url: URL
    private let writer = DispatchQueue(label: "local.lumacast.library-writer", qos: .utility)
    private var checkpointURL: URL { url.appendingPathExtension("position") }

    private var backupURL: URL { url.appendingPathExtension("backup") }
    private(set) var canSave = true
    private var lockFD: Int32 = -1
    private(set) var inUseByAnotherInstance = false
    private(set) var ownerPID: pid_t?
    private var validatedPrimary: FileVersion?
    // Initialized during restore, then accessed only by the serial writer.
    // The main actor can already be working with a newer, uncommitted revision.
    private var committedRevision: UUID?
    private var needsBackup = false
    private var historyToForget = Set<UUID>() // writer queue
    private var backupOnlyLinkedRows: [UUID: Set<UUID>] = [:] // writer queue

    func forgetHistory(_ ids: Set<UUID>) {
        guard canSave, !ids.isEmpty else { return }
        writer.async { self.historyToForget.formUnion(ids) }
    }

    private struct FileVersion: Equatable {
        let inode: ino_t
        let size: off_t
        let changeSeconds: Int
        let changeNanoseconds: Int

        init?(_ url: URL) {
            var value = stat()
            guard stat(url.path, &value) == 0 else { return nil }
            inode = value.st_ino
            size = value.st_size
            changeSeconds = value.st_ctimespec.tv_sec
            changeNanoseconds = value.st_ctimespec.tv_nsec
        }
    }

    init(url: URL?) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.url = url ?? base.appendingPathComponent("LumaCast", isDirectory: true).appendingPathComponent("queue.json")
        // The manifest is replaced atomically. Lock a stable sibling inode and
        // keep it until the last queued checkpoint has finished writing.
        do {
            try FileManager.default.createDirectory(at: self.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fd = open(self.url.appendingPathExtension("lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw POSIXError(.EACCES) }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                lockFD = fd
                var pid = getpid()
                _ = pwrite(fd, &pid, MemoryLayout<pid_t>.size, 0)
            } else {
                inUseByAnotherInstance = errno == EWOULDBLOCK
                var pid: pid_t = 0
                if inUseByAnotherInstance, pread(fd, &pid, MemoryLayout<pid_t>.size, 0) == MemoryLayout<pid_t>.size, pid > 0 { ownerPID = pid }
                close(fd)
                canSave = false
            }
        } catch { canSave = false }
    }

    deinit { if lockFD >= 0 { close(lockFD) } }

    private enum Manifest {
        case loaded(LibraryState), missing, damaged(Data), unreadable
    }

    private func manifest(at location: URL) -> Manifest {
        let data: Data
        do { data = try Data(contentsOf: location) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return .missing }
        catch { return .unreadable }
        do { return .loaded(try JSONDecoder().decode(LibraryState.self, from: data)) }
        catch { return .damaged(data) }
    }

    fileprivate func read() -> (state: LibraryState?, notice: String?, recovered: Bool) {
        if inUseByAnotherInstance { return (nil, L10n.text("Another instance of LumaCast already has this library open."), false) }
        let primary = manifest(at: url)
        if case let .loaded(state) = primary {
            validatedPrimary = FileVersion(url)
            committedRevision = state.revision
            if canSave { writer.async { self.inspectOldHistory(against: state) } }
            return (state, canSave ? nil : L10n.text("Couldn’t open the library for writing. Check available disk space and permissions."), false)
        }
        let backup = manifest(at: backupURL)
        var damaged = false
        for (result, path) in [(primary, url), (backup, backupURL)] {
            switch result {
            case .damaged:
                damaged = true
                if path == backupURL { needsBackup = true }
                // Keep the original bytes for recovery before allowing any new save.
                if canSave {
                    do { try archiveDamaged(path) }
                    catch { canSave = false }
                }
            case .unreadable: canSave = false
            default: break
            }
        }
        let backupState: LibraryState?
        switch backup {
        case let .loaded(saved): backupState = saved
        case let .damaged(data): backupState = LibraryState.recovering(data, using: nil)
        default: backupState = nil
        }
        let repaired: LibraryState?
        if case let .damaged(data) = primary {
            repaired = LibraryState.recovering(data, using: backupState)
        } else { repaired = nil }
        let state = repaired ?? backupState
        if !canSave {
            return (state, L10n.text("Couldn’t read the library files. Check permissions and restart LumaCast to save changes."), false)
        }
        if var state {
            _ = state.migrateIfNeeded()
            // Commit the recovered revision now, before another launch can see only an older backup.
            do {
                try writeManifest(JSONEncoder().encode(state))
                committedRevision = state.revision
            }
            catch { return (state, L10n.text("The library was recovered, but it couldn’t be saved. Check available disk space and permissions."), true) }
            let recovered = state
            writer.async { self.inspectOldHistory(against: recovered) }
            return (state, repaired != nil ? L10n.text("The library was recovered. The damaged file was saved separately.") :
                                  L10n.text("The library was recovered from a backup."), true)
        }
        return (nil, damaged ? L10n.text("Couldn’t recover the library. The damaged files were saved alongside queue.json.") : nil, false)
    }

    private func archiveDamaged(_ path: URL) throws {
        let fm = FileManager.default
        var suffix = "damaged-"
        if let stamp = FileVersion(path) {
            suffix += "\(stamp.inode)-\(stamp.changeSeconds)-\(stamp.changeNanoseconds)"
        } else { suffix += UUID().uuidString }
        var archive = path.appendingPathExtension(suffix)
        if fm.fileExists(atPath: archive.path) {
            if fm.contentsEqual(atPath: path.path, andPath: archive.path) { return }
            archive = path.appendingPathExtension(suffix + "-" + UUID().uuidString)
        }
        // The primary remains in place until its repaired replacement is durable.
        try fm.copyItem(at: path, to: archive)
    }

    // Older releases could leave an expired transfer in the backup alone. Compare
    // once off the UI thread. A dormant disk is never scanned or modified here.
    private func inspectOldHistory(against current: LibraryState) {
        // Preserve each manifest's own revision and checkpoint. Normal backup
        // rotation would replace the older, independently restorable history.
        var migrated = current
        if migrated.migrateIfNeeded(), let validatedPrimary, FileVersion(url) == validatedPrimary {
            do {
                try JSONEncoder().encode(migrated).write(to: url, options: .atomic)
                self.validatedPrimary = FileVersion(url)
            } catch { Self.log.debug("Could not migrate the library: \(error.localizedDescription, privacy: .private)") }
        }
        let currentIDs = Set(current.items.map(\.id))
        do { try removeUnownedCheckpoint(keeping: currentIDs) }
        catch { Self.log.debug("Could not remove an obsolete library checkpoint: \(error.localizedDescription, privacy: .private)") }
        guard case var .loaded(backup) = manifest(at: backupURL) else { return }
        let linked = Set((current.folders ?? []).compactMap { $0.directoryURL == nil ? nil : $0.id })
        for row in backup.items where !currentIDs.contains(row.id) {
            if let folder = row.folderID, linked.contains(folder) { backupOnlyLinkedRows[folder, default: []].insert(row.id) }
        }
        let now = Date()
        var expired = Set((backup.recentLinkedMoves ?? []).filter { !LinkedMoveHistory.isRecent($0.date, at: now) }.map { $0.episode.id })
        for entry in backup.recentLinkedArrivals ?? [] where !LinkedMoveHistory.isRecent(entry.date, at: now) {
            expired.formUnion([entry.sourceID, entry.newID])
        }
        let oldRows = Set(backup.items.map(\.id))
        var adjustedMarker = false
        for (folder, var marker) in backup.completedSeries ?? [:] {
            if let id = marker.itemID, !oldRows.contains(id) {
                marker.itemID = nil
                backup.completedSeries?[folder] = marker
                adjustedMarker = true
            }
        }
        let migratedBackup = backup.migrateIfNeeded()
        guard !expired.isEmpty || adjustedMarker || migratedBackup else { return }
        if !expired.isEmpty { backup.redactHistory(expired, matching: current) }
        do { try JSONEncoder().encode(backup).write(to: backupURL, options: .atomic) }
        catch { historyToForget.formUnion(expired) }
    }

    func confirmLinkedListing(in folder: UUID, rows: [QueueItem], onCleanup: @escaping @MainActor () -> Void) {
        guard canSave else { return }
        writer.async {
            guard let candidates = self.backupOnlyLinkedRows.removeValue(forKey: folder) else { return }
            let absent = candidates.subtracting(rows.map(\.id))
            guard !absent.isEmpty else { return }
            self.historyToForget.formUnion(absent)
            Task { @MainActor in onCleanup() }
        }
    }

    private func removeUnownedCheckpoint(keeping ids: Set<UUID>) throws {
        let data: Data
        do { data = try Data(contentsOf: checkpointURL) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return }
        if let record = try? JSONDecoder().decode(PlaybackCheckpoint.self, from: data), ids.contains(record.itemID) { return }
        try FileManager.default.removeItem(at: checkpointURL)
    }

    // Rotate a separate copy, then atomically replace the primary. A crash at
    // either rename leaves a complete manifest, and a failed write keeps its predecessor.
    private func writeManifest(_ data: Data, cleaning snapshot: LibraryState? = nil) throws {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let current = FileVersion(url)
        if let current, current != validatedPrimary {
            // An external edit during this session must not rotate corrupt data over a good backup.
            switch manifest(at: url) {
            case .loaded: validatedPrimary = current
            case .damaged: try archiveDamaged(url)
            case .missing: break
            case .unreadable: throw CocoaError(.fileReadNoPermission)
            }
        }
        if !historyToForget.isEmpty, let snapshot {
            let source = current != nil && current == validatedPrimary ? url : backupURL
            switch manifest(at: source) {
            case var .loaded(previous):
                previous.redactHistory(historyToForget, matching: snapshot)
                try JSONEncoder().encode(previous).write(to: backupURL, options: .atomic)
            case .damaged:
                try archiveDamaged(source)
                try data.write(to: backupURL, options: .atomic)
            case .missing: try data.write(to: backupURL, options: .atomic)
            case .unreadable: throw CocoaError(.fileReadNoPermission)
            }
            needsBackup = false
        } else if let current, current == validatedPrimary {
            let staging = directory.appendingPathComponent(".lumacast-backup-" + UUID().uuidString)
            defer { try? fm.removeItem(at: staging) }
            try fm.copyItem(at: url, to: staging)
            guard rename(staging.path, backupURL.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } else if needsBackup || !fm.fileExists(atPath: backupURL.path) {
            try data.write(to: backupURL, options: .atomic)
            needsBackup = false
        }
        try data.write(to: url, options: .atomic)
        validatedPrimary = FileVersion(url)
        if !historyToForget.isEmpty, let snapshot {
            try removeUnownedCheckpoint(keeping: Set(snapshot.items.map(\.id)))
            historyToForget.removeAll(keepingCapacity: false)
        }
    }

    fileprivate func checkpoint(for revision: UUID?) -> PlaybackCheckpoint? {
        guard let revision, let data = try? Data(contentsOf: checkpointURL),
              let saved = try? JSONDecoder().decode(PlaybackCheckpoint.self, from: data),
              saved.revision == revision, saved.seconds.isFinite, saved.seconds >= 0 else { return nil }
        return saved
    }

    fileprivate func save(_ state: LibraryState, onError: @escaping @MainActor (Error) -> Void) {
        writer.async { [self] in
            do {
                try writeManifest(JSONEncoder().encode(state), cleaning: state)
                committedRevision = state.revision
            } catch {
                Task { @MainActor in onError(error) }
            }
        }
    }

    fileprivate func save(_ checkpoint: PlaybackCheckpoint, onError: @escaping @MainActor (Error) -> Void) {
        writer.async { [self] in
            // A failed manifest write already reports an error. Preserve the last
            // usable checkpoint until a replacement manifest actually succeeds.
            guard committedRevision == checkpoint.revision else { return }
            do {
                try JSONEncoder().encode(checkpoint).write(to: checkpointURL, options: .atomic)
            } catch {
                Task { @MainActor in onError(error) }
            }
        }
    }

    func finishWrites() { writer.sync {} }

    func finishAndUnlock() {
        finishWrites()
        canSave = false
        if lockFD >= 0 {
            close(lockFD)
            lockFD = -1
        }
    }
}

// A manifest may predate folder validation or have been edited while the app
// was closed. Keep the first occurrence and break only the invalid parent edge.
private struct RestoredFolders {
    var folders: [SeriesFolder]
    var repaired: Bool

    init(_ saved: [SeriesFolder], rootID: UUID) {
        var ids = Set<UUID>()
        folders = saved.filter { $0.id != rootID && ids.insert($0.id).inserted }
        repaired = folders.count != saved.count
        let index = Dictionary(uniqueKeysWithValues: folders.enumerated().map { ($0.element.id, $0.offset) })
        var visited = Set<UUID>()
        for start in folders.indices where !visited.contains(folders[start].id) {
            var path = Set<UUID>()
            var current = start
            while let parent = folders[current].parentID, !visited.contains(folders[current].id) {
                path.insert(folders[current].id)
                guard let next = index[parent], !path.contains(parent) else {
                    folders[current].parentID = nil
                    repaired = true
                    break
                }
                current = next
            }
            visited.formUnion(path)
            visited.insert(folders[current].id)
        }
    }
}

extension PlayerStore {
    func restore() -> Bool {
        let loaded = persistence.read()
        if let notice = loaded.notice { message = notice }
        guard let state = loaded.state else { return false }
        let tree = RestoredFolders(state.folders ?? [], rootID: Self.rootQueue)
        var repaired = tree.repaired || loaded.recovered
        folders = tree.folders.map { folder in
            var restored = folder
            if var url = restored.directoryURL {
                var bookmark = restored.bookmark
                if FileAccess.resolveBookmark(url: &url, bookmark: &bookmark), !FileAccess.isInTrash(url),
                   folder.rootIdentity == nil || LinkedRootIdentity(at: url) == folder.rootIdentity {
                    if restored.name == folder.directoryURL?.lastPathComponent { restored.name = url.lastPathComponent }
                    restored.directoryURL = url
                    restored.bookmark = bookmark
                    repaired = true
                }
            }
            return restored
        }
        let folderIDs = Set(folders.map(\.id))
        let linkedIDs = Set(folders.compactMap { $0.directoryURL == nil ? nil : $0.id })
        folderPlaybackSettings = (state.folderPlaybackSettings ?? [:]).filter {
            ($0.key == Self.rootQueue || folderIDs.contains($0.key)) && $0.value != .init()
        }
        if let columns = state.libraryColumnVisibility, ["all", "double", "detail"].contains(columns) {
            libraryColumnVisibility = columns
        }
        collapsedFolderIDs = (state.collapsedFolderIDs ?? []).intersection(folderIDs)
        selectedFolderID = state.selectedFolderID.flatMap { folderIDs.contains($0) ? $0 : nil }
        var restoredQueues: [UUID: [QueueItem]] = [:]
        for record in state.items {
            guard folderForItem[record.id] == nil else { repaired = true; continue }
            let queue = record.folderID.flatMap { folderIDs.contains($0) ? $0 : nil } ?? Self.rootQueue
            // A restored row is immediately displayable. Resolve its security-scoped
            // URLs when it is actually probed or played, outside the main actor.
            let restored = QueueItem(id: record.id, url: record.url, info: nil, position: max(0,record.position),
                             bookmark: record.bookmark, externalSubtitle: record.externalSubtitle,
                             subtitlesEnabled: record.subtitlesEnabled ?? QueueItem.defaultSubtitlesEnabled,
                             subtitleIndex: record.subtitleIndex,
                             fileID: record.fileID, modificationStamp: record.modificationStamp, audioIndex: record.audioIndex, wantsRemux: record.wantsRemux ?? false,
                             explicitAutomaticAudio: record.explicitAutomaticAudio ?? false, watched: record.watched ?? false,
                             needsBookmarkResolution: record.bookmark != nil && !linkedIDs.contains(queue))
            restoredQueues[queue, default: []].append(restored)
            folderForItem[restored.id] = queue
        }
        queues = restoredQueues
        let selections = state.savedSelections ?? [:]
        savedSelections = selections.filter { folderForItem[$0.value] == $0.key }
        restoreResume(state.resumes, legacySelection: state.selection)
        completedSeries = (state.completedSeries ?? [:]).filter { ($0.key == Self.rootQueue || folderIDs.contains($0.key)) && resumeItems[$0.key] == nil }
        let oldMoves = linkedMoves.restore(state.recentLinkedMoves ?? [], arrivals: state.recentLinkedArrivals ?? [], folderIDs: linkedIDs)
        var cleanedCompletion = false
        for (queue, var marker) in completedSeries {
            if let id = marker.itemID, folderForItem[id] != queue {
                persistence.forgetHistory([id])
                marker.itemID = nil
                cleanedCompletion = true
            }
            if !linkedIDs.contains(queue), marker.relativePath != nil {
                marker.relativePath = nil
                cleanedCompletion = true
            }
            completedSeries[queue] = marker
        }
        let last = savedSelections[displayedQueue] ?? state.selection
        selection = items.first(where: { $0.id == last })?.id ?? items.first?.id
        libraryRevision = state.revision
        needsSnapshot = repaired || oldMoves || cleanedCompletion || state.revision == nil || selections.count != savedSelections.count ||
            state.resumes?.count != resumeItems.count || (state.collapsedFolderIDs?.count ?? 0) != collapsedFolderIDs.count
        if let saved = persistence.checkpoint(for: state.revision), let queue = folderForItem[saved.itemID],
           saved.folderID == nil || (saved.folderID == queue && resumeItems[queue] == saved.itemID),
           let asset = item(saved.itemID) {
            asset.position = saved.seconds
            resumeItems[queue] = saved.itemID
            needsSnapshot = true
        }
        let coalesced = coalesceRestoredManualRows()
        if coalesced { needsSnapshot = true }
        lastDeviceLocation = state.deviceDescriptionURL.map { SSDPLocation(url: $0, advertisedHost: state.deviceAdvertisedHost) }
        lastDeviceID = state.deviceID
        preferences = state.preferences ?? PlaybackPreferences(nextEpisode: state.autoNext ? .immediately : .stop)
        return oldMoves || cleanedCompletion || coalesced
    }

    func persist() {
        guard !restoring, persistence.canSave else { return }
        // An explicit commit already includes every pending edit.
        saveJob?.cancel()
        saveJob = nil
        let revision = UUID()
        let records = ([Self.rootQueue] + folders.map(\.id)).flatMap { queue in
            (queues[queue] ?? []).map {
                SavedItem(folderID: queue == Self.rootQueue ? nil : queue, fileID: $0.fileID, modificationStamp: $0.modificationStamp,
                      id: $0.id, url: $0.url, bookmark: $0.bookmark, position: $0.position,
                      audioIndex: $0.audioIndex, wantsRemux: $0.wantsRemux, externalSubtitle: $0.externalSubtitle,
                      subtitlesEnabled: $0.subtitlesEnabled, subtitleIndex: $0.subtitleIndex,
                      explicitAutomaticAudio: $0.explicitAutomaticAudio ? true : nil, watched: $0.watched ? true : nil)
            }
        }
        let state = LibraryState(folders: folders, selectedFolderID: selectedFolderID, savedSelections: savedSelections,
                                 folderPlaybackSettings: folderPlaybackSettings.isEmpty ? nil : folderPlaybackSettings,
                                 completedSeries: completedSeries.isEmpty ? nil : completedSeries, recentLinkedMoves: linkedMoves.snapshot(),
                                 recentLinkedArrivals: linkedMoves.arrivals.isEmpty ? nil : Array(linkedMoves.arrivals.values),
                                 resumes: resumeSnapshot(), collapsedFolderIDs: collapsedFolderIDs,
                                 libraryColumnVisibility: libraryColumnVisibility, revision: revision, items: records, selection: selection, deviceDescriptionURL: lastDeviceLocation?.url,
                                 deviceAdvertisedHost: lastDeviceLocation?.advertisedHost, deviceID: lastDeviceID,
                                 autoNext: preferences.nextEpisode != .stop, preferences: preferences)
        libraryRevision = revision
        lastSave = Date()
        needsSnapshot = false
        persistence.save(state) { [weak self] error in
            guard let self, libraryRevision == revision else { return }
            libraryRevision = nil
            needsSnapshot = true
            Self.log.error("Library save failed: \(error.localizedDescription, privacy: .private)")
            guard !shuttingDown else { return }
            switch (error as? CocoaError)?.code {
            case .fileWriteOutOfSpace:
                message = L10n.text("Couldn’t save the library. Free up some space on your Mac.")
            case .fileWriteNoPermission, .fileWriteVolumeReadOnly:
                message = L10n.text("Couldn’t save the library. LumaCast needs write permission.")
            default:
                message = L10n.text("Couldn’t save changes to the library.")
            }
        }
    }

    func scheduleSave() {
        guard !restoring, !shuttingDown else { return }
        needsSnapshot = true
        saveJob?.cancel()
        saveJob = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            if !Task.isCancelled { self?.persist() }
        }
    }

    func record(_ newPosition: Double) {
        guard newPosition.isFinite, newPosition >= 0 else { return }
        if position != newPosition { position = newPosition }
        guard confirmedPosition != newPosition else { return }
        confirmedPosition = newPosition
        activeItem?.position = newPosition
        needsSnapshot = true
        if Date().timeIntervalSince(lastSave) >= 8 { checkpointProgress() }
    }

    func checkpointProgress() {
        guard persistence.canSave, let id = currentID, let queue = folderForItem[id], resumeItems[queue] == id else { return }
        guard let revision = libraryRevision else { persist(); return }
        // A crash may interrupt a later move or deletion. Validate both manifest
        // revision and folder membership before restoring a checkpoint.
        let saved = PlaybackCheckpoint(folderID: queue, revision: revision, itemID: id, seconds: confirmedPosition)
        lastSave = Date()
        persistence.save(saved) { [weak self] _ in
            guard let self, !shuttingDown, libraryRevision == revision else { return }
            scheduleSave()
        }
    }
}
