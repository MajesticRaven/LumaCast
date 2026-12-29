import Darwin
import Foundation
import os

// Bound the number of open directory handles across all linked series. A folder
// over the budget still reconciles on a timer. Leave descriptors for streaming.
final class SeriesWatchBudget: @unchecked Sendable {
    static let shared = SeriesWatchBudget()
    private let lock = NSLock()
    private var available = 96

    func reserve() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard available > 0 else { return false }
        available -= 1
        return true
    }

    func release() {
        lock.lock()
        available += 1
        lock.unlock()
    }
}

final class SeriesDirectoryWorker: @unchecked Sendable {
    private struct Watch {
        let id: String
        let source: DispatchSourceFileSystemObject
    }

    private struct Listing: Equatable {
        let id: String
        let path: String
        var directories: [URL] = []
        var files: [SeriesDirectoryEntry] = []
        var unreadableFiles: [String] = []
    }

    private let root: URL
    private let accessURL: URL
    private var knownRoot: LinkedRootIdentity?
    private var loadLegacyEpisodes: (@Sendable () -> LinkedRootIdentity.LegacyEpisodes?)?
    private var legacyEpisodes: LinkedRootIdentity.LegacyEpisodes?
    // A sleeping volume cannot block playback or updates to another series.
    private let queue = DispatchQueue(label: "local.lumacast.series-directory", qos: .utility)
    private let stopped = OSAllocatedUnfairLock(initialState: false)
    private let movedRoot: (@Sendable () -> URL?)?
    private var didMove: (@Sendable (URL) -> Void)?
    private var volumes: [dev_t: String] = [:]
    private var stream: DirectoryEventStream?
    private var nextStreamAttempt = DispatchTime.now()
    private var streamNeedsRestart = false
    private var listings: [String: Listing] = [:]
    private var dirty = Set<String>()
    private var fullScan = true
    private var retryDelay = 4
    private var subtreeRetryDelay = 4
    private var subtreeRetryAt = DispatchTime.distantFuture
    private var lastScan = Date.distantPast
    private var lastFullScan = Date.distantPast
    private var lastUncoveredScan = Date.distantPast
    private var uncoveredInterval: TimeInterval = 10
    private let contentCheckInterval: TimeInterval = 120
    private var watches: [String: Watch] = [:]
    private var refreshTimer: DispatchSourceTimer?
    private var pendingScan: DispatchWorkItem?
    private var change: (@Sendable (SeriesDirectorySnapshot?) -> Void)?
    private var lastSnapshot: SeriesDirectorySnapshot?
    private var hasScanned = false
    private var scoped = false

    init(root: URL, accessURL: URL, knownRoot: LinkedRootIdentity? = nil,
         loadLegacyEpisodes: (@Sendable () -> LinkedRootIdentity.LegacyEpisodes?)? = nil, movedRoot: (@Sendable () -> URL?)? = nil) {
        self.knownRoot = knownRoot
        self.loadLegacyEpisodes = loadLegacyEpisodes
        self.movedRoot = movedRoot
        self.root = root
        self.accessURL = accessURL
    }

    func start(onMove: (@Sendable (URL) -> Void)? = nil, _ callback: @escaping @Sendable (SeriesDirectorySnapshot?) -> Void) {
        queue.async { [self] in
            change = callback
            didMove = onMove
            scoped = accessURL.startAccessingSecurityScopedResource()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                if Date().timeIntervalSince(self.lastFullScan) >= self.contentCheckInterval {
                    self.fullScan = true
                } else {
                    self.dirty.formUnion(self.listings.keys.filter { self.watches[$0] == nil })
                }
                self.scan(checkingUncovered: true)
            }
            refreshTimer = timer
            timer.resume()
            scan()
        }
    }

    func refresh(afterActivation: Bool) {
        queue.async { [self] in
            if afterActivation {
                if stream != nil { return }
                // Reconcile after sleep, while avoiding a scan for every focus
                // change when switching between Finder and the player.
                let offline = lastSnapshot == nil
                if Date().timeIntervalSince(offline ? lastScan : lastFullScan) < (offline ? 4 : 30) { return }
            }
            fullScan = true
            scheduleScan()
        }
    }

    func stop() {
        stopped.withLock { $0 = true }
        queue.async { [self] in
            change = nil
            didMove = nil
            stream = nil
            listings.removeAll()
            pendingScan?.cancel()
            pendingScan = nil
            refreshTimer?.cancel()
            refreshTimer = nil
            for watch in watches.values { watch.source.cancel() }
            watches.removeAll()
            if scoped {
                accessURL.stopAccessingSecurityScopedResource()
                scoped = false
            }
        }
    }

    private func scheduleScan() {
        guard change != nil, pendingScan == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.scan() }
        pendingScan = work
        queue.asyncAfter(deadline: .now() + .milliseconds(400), execute: work)
    }

    private func startEventStreamIfPossible() {
        if streamNeedsRestart {
            stream = nil
            nextStreamAttempt = .now()
            streamNeedsRestart = false
        }
        guard stream == nil, DispatchTime.now() >= nextStreamAttempt else { return }
        // A temporary FSEvents failure must not leave an otherwise local series
        // on vnode descriptors and periodic scans for the rest of this launch.
        nextStreamAttempt = .now() + contentCheckInterval
        let sourcePath = root.path
        guard let resolved = realpath(sourcePath, nil) else { return }
        let canonicalPath = String(cString: resolved)
        free(resolved)
        let canonicalRoot = URL(fileURLWithPath: canonicalPath, isDirectory: true)
        stream = DirectoryEventStream(root: canonicalRoot, queue: queue) { [weak self] paths, mustRescan in
            guard let self else { return }
            if mustRescan {
                self.fullScan = true
                self.streamNeedsRestart = true
            } else {
                // Keep original URLs stable when the linked folder contains an
                // alias such as /var, while FSEvents reports /private/var.
                for path in paths {
                    self.dirty.insert(path)
                    if path == canonicalPath || path == sourcePath {
                        self.dirty.insert(sourcePath)
                        self.dirty.insert(canonicalPath)
                    } else if path.hasPrefix(canonicalPath + "/") {
                        self.dirty.insert(sourcePath + path.dropFirst(canonicalPath.count))
                    } else if path.hasPrefix(sourcePath + "/") {
                        self.dirty.insert(canonicalPath + path.dropFirst(sourcePath.count))
                    } else { self.fullScan = true }
                }
            }
            self.scheduleScan()
        }
    }

    private enum RootState { case available, moved(URL), removed, unavailable }

    private func rootState(at directoryID: String?) -> RootState {
        guard let movedRoot else { return .available }
        guard directoryID == nil || listings[root.path]?.id != directoryID || streamNeedsRestart || FileAccess.isInTrash(root) else {
            return .available
        }
        let current = directoryID.flatMap { _ in LinkedRootIdentity(at: root) }
        if directoryID != nil, FileAccess.isInTrash(root) {
            return knownRoot == nil || knownRoot == current ? .removed : .unavailable
        }
        if let destination = movedRoot() {
            guard knownRoot == nil || LinkedRootIdentity(at: destination) == knownRoot else { return .unavailable }
            return FileAccess.isInTrash(destination) ? .removed : .moved(destination)
        }
        if let knownRoot, current != knownRoot {
            switch knownRoot.locate(near: root) {
            case .deleted:
                self.knownRoot = nil
                return .removed
            case .present(let destination):
                if FileAccess.isInTrash(destination) { return .removed }
                if destination.resolvingSymlinksInPath().standardizedFileURL.path != root.resolvingSymlinksInPath().standardizedFileURL.path {
                    return .moved(destination)
                }
            case .unknown: break
            }
            return .unavailable
        }
        if let current {
            knownRoot = current
            loadLegacyEpisodes = nil
            legacyEpisodes = nil
        } else if directoryID == nil, knownRoot == nil {
            if let loadLegacyEpisodes {
                legacyEpisodes = loadLegacyEpisodes()
                self.loadLegacyEpisodes = nil
            }
            if legacyEpisodes?.allRemoved(near: root, cancelled: { stopped.withLock { $0 } }) == true {
                legacyEpisodes = nil
                return .removed
            }
        }
        return .available
    }

    private func scan(checkingUncovered: Bool = false) {
        guard let change, !stopped.withLock({ $0 }) else { return }
        pendingScan?.cancel()
        pendingScan = nil
        var wanted = Set<String>()
        var fullyWatched = true
        var changed = false
        var complete = true
        var removedRoot = false
        var unreadable = Set<String>()
        let lastUnreadable = lastSnapshot?.unreadableSubtrees ?? []
        if .now() >= subtreeRetryAt {
            for path in lastUnreadable {
                dirty.insert(path)
                let parent = (path as NSString).deletingLastPathComponent
                dirty.insert(parent == listings[root.path]?.path ? root.path : parent)
            }
        }
        do {
            let found = try? directoryIdentity(root)
            switch rootState(at: found) {
            case .available: break
            case .moved(let destination):
                didMove?(destination)
                return
            case .removed:
                removedRoot = true
                throw CocoaError(.fileReadNoSuchFile)
            case .unavailable: throw CocoaError(.fileReadUnknown)
            }
            guard let rootID = found else { throw CocoaError(.fileReadNoSuchFile) }
            if listings[root.path]?.id != rootID {
                fullScan = true
                streamNeedsRestart = true
            }
            if fullScan { volumes.removeAll(keepingCapacity: true) }
            startEventStreamIfPossible()
            var pending = [(url: root, parentWasListed: true)]
            while let (directory, parentWasListed) = pending.popLast() {
                if stopped.withLock({ $0 }) { return }
                let path = directory.path
                wanted.insert(path)
                let cached = listings[path]
                if lastUnreadable.contains(path), !parentWasListed, !fullScan, !dirty.contains(path) {
                    unreadable.insert(path)
                    continue
                }
                // A clean parent still names its original children. Only trust a
                // clean child's identity while its subtree or vnode is watched.
                if let cached, !parentWasListed, !fullScan, !dirty.contains(path),
                   stream != nil || watches[path]?.id == cached.id {
                    for child in cached.directories { pending.append((child, false)) }
                    continue
                }
                do {
                    let id = directory == root ? rootID : try directoryIdentity(directory)
                    // Install before listing: changes during enumeration schedule a second pass.
                    if stream == nil, watches[path]?.id != id {
                        if watch(directory, identity: id) { dirty.insert(path) }
                        else { fullyWatched = false }
                    }
                    if let cached, cached.id == id, !fullScan, !dirty.contains(path) {
                        for child in cached.directories { pending.append((child, false)) }
                        continue
                    }
                    let listing = try list(directory, identity: id)
                    for child in listing.directories { pending.append((child, true)) }
                    if cached != listing { changed = true }
                    listings[path] = listing
                } catch {
                    guard directory != root else { throw error }
                    unreadable.insert(path)
                    if listings.removeValue(forKey: path) != nil { changed = true }
                }
            }
            // A volume can disappear halfway through a listing. Validate the root
            // before publishing any entries or treating omissions as removals.
            complete = try directoryIdentity(root) == rootID
        } catch { complete = false }

        for path in Array(watches.keys) where stream != nil || !wanted.contains(path) {
            watches.removeValue(forKey: path)?.source.cancel()
        }
        dirty.removeAll(keepingCapacity: true)
        lastScan = Date()
        guard complete else {
            stream = nil
            nextStreamAttempt = .now()
            fullScan = true
            // The next successful scan must rebuild all listings. Do not retain
            // a stale directory tree for a disconnected volume.
            listings.removeAll()
            volumes.removeAll()
            subtreeRetryDelay = 4
            subtreeRetryAt = .distantFuture
            refreshTimer?.schedule(deadline: .now() + .seconds(retryDelay), leeway: .milliseconds(400))
            retryDelay = min(retryDelay * 2, 60)
            let outcome = removedRoot ? SeriesDirectorySnapshot(files: [], rootIdentity: knownRoot, removedRoot: true) : nil
            if !hasScanned || lastSnapshot != outcome {
                hasScanned = true
                lastSnapshot = outcome
                change(outcome)
            }
            return
        }
        if fullScan {
            lastFullScan = lastScan
            lastUncoveredScan = lastScan
            uncoveredInterval = 10
        } else if checkingUncovered {
            lastUncoveredScan = lastScan
            uncoveredInterval = changed ? 10 : min(60, uncoveredInterval * 2)
        } else if changed { uncoveredInterval = 10 }
        fullScan = false
        retryDelay = 4
        for path in Array(listings.keys) where !wanted.contains(path) {
            listings.removeValue(forKey: path)
            changed = true
        }
        for listing in listings.values where !listing.unreadableFiles.isEmpty {
            unreadable.formUnion(listing.unreadableFiles)
        }
        if unreadable.isEmpty {
            subtreeRetryDelay = 4
            subtreeRetryAt = .distantFuture
        } else if unreadable != lastUnreadable || .now() >= subtreeRetryAt {
            subtreeRetryAt = .now() + .seconds(subtreeRetryDelay)
            subtreeRetryDelay = min(subtreeRetryDelay * 2, 60)
        }
        if stream == nil {
            // Content-only edits can escape a directory vnode even with full coverage.
            // Poll uncovered names more often. Neither deadline is postponed by
            // a change notification from another season.
            let fullCheck = lastFullScan.addingTimeInterval(contentCheckInterval)
            let next = fullyWatched ? fullCheck : min(fullCheck, lastUncoveredScan.addingTimeInterval(uncoveredInterval))
            refreshTimer?.schedule(deadline: min(.now() + max(0, next.timeIntervalSinceNow), subtreeRetryAt), leeway: .seconds(1))
        } else {
            // Recursive notifications cover readable paths. Only failed
            // subtrees need a retry deadline when the event stream is active.
            refreshTimer?.schedule(deadline: subtreeRetryAt, leeway: .seconds(1))
        }
        guard changed || unreadable != lastUnreadable || lastSnapshot == nil || lastSnapshot?.removedRoot == true else { return }
        let files = listings.values.lazy.flatMap(\.files).map { (path: $0.url.path, file: $0) }.sorted {
            let order = $0.path.localizedStandardCompare($1.path)
            return order == .orderedSame ? $0.path < $1.path : order == .orderedAscending
        }.map(\.file)
        var snapshot = SeriesDirectorySnapshot(files: files, rootIdentity: knownRoot, unreadableSubtrees: unreadable)
        if !unreadable.isEmpty {
            // Foundation can enumerate /tmp as /private/tmp. Use the same
            // spelling as the returned children, even when a subtree is denied.
            let listedRoot = listings[root.path]?.path ?? root.path
            let prefix = listedRoot.hasSuffix("/") ? listedRoot : listedRoot + "/"
            snapshot.unreadableRelativePaths = unreadable.map { path in
                path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
            }.sorted()
            if listedRoot != root.path {
                snapshot.unreadableAliases = Set(snapshot.unreadableRelativePaths.map { root.path + "/" + $0 })
            }
        }
        if snapshot != lastSnapshot {
            hasScanned = true
            lastSnapshot = snapshot
            change(snapshot)
        }
    }

    private func list(_ directory: URL, identity id: String) throws -> Listing {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isReadableKey]
        let children = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
        var listing = Listing(id: id, path: children.first?.deletingLastPathComponent().path ?? directory.path)
        var types = VideoExtensionFilter()
        for (index, child) in children.enumerated() {
            if index.isMultiple(of: 128) && stopped.withLock({ $0 }) { throw CancellationError() }
            let isVideo = types.accepts(child)
            // The listing supplies this flag in bulk. Sidecars need no separate
            // stat call, which also avoids a round trip per file on network shares.
            if !isVideo, try child.resourceValues(forKeys: keys).isDirectory == false { continue }
            var s = stat()
            guard child.withUnsafeFileSystemRepresentation({ path in path.map { lstat($0, &s) == 0 } ?? false }) else {
                if errno == ENOENT { continue }
                throw CocoaError(.fileReadUnknown)
            }
            let kind = s.st_mode & S_IFMT
            if kind == S_IFDIR {
                let values = try child.resourceValues(forKeys: [.isPackageKey])
                if values.isPackage != true { listing.directories.append(child) }
            } else if kind == S_IFREG, isVideo {
                if try child.resourceValues(forKeys: keys).isReadable == false {
                    listing.unreadableFiles.append(child.path)
                    continue
                }
                let stamp = SeriesDirectoryEntry.stamp(at: child, attributes: s)
                let volume: String
                if let cached = volumes[s.st_dev] { volume = cached }
                else {
                    let uuid = try? child.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
                    volume = uuid?.lowercased() ?? String(s.st_dev)
                    volumes[s.st_dev] = volume
                }
                let id = "\(volume):\(s.st_ino):\(s.st_birthtimespec.tv_sec):\(s.st_birthtimespec.tv_nsec)"
                listing.files.append(SeriesDirectoryEntry(url: child, fileID: id, modificationStamp: stamp))
            }
        }
        return listing
    }

    private func identity(_ s: stat) -> String {
        "\(s.st_dev):\(s.st_ino):\(s.st_birthtimespec.tv_sec):\(s.st_birthtimespec.tv_nsec)"
    }

    private func directoryIdentity(_ url: URL) throws -> String {
        var s = stat()
        // The user may have linked a root alias. Descendant symlinks are
        // excluded, including replacements for previously listed directories.
        guard url.withUnsafeFileSystemRepresentation({ path in
            path.map { url == root ? stat($0, &s) : lstat($0, &s) } == 0
        }),
              s.st_mode & S_IFMT == S_IFDIR else { throw CocoaError(.fileReadNoSuchFile) }
        return identity(s)
    }

    private func watch(_ directory: URL, identity: String) -> Bool {
        let path = directory.path
        if watches[path]?.id == identity { return true }
        watches.removeValue(forKey: path)?.source.cancel()
        guard SeriesWatchBudget.shared.reserve() else { return false }
        let fd = directory.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_EVTONLY | O_CLOEXEC | O_DIRECTORY) } ?? -1
        }
        guard fd >= 0 else { SeriesWatchBudget.shared.release(); return false }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .revoke, .attrib, .link], queue: queue)
        source.setEventHandler { [weak self] in
            self?.dirty.insert(path)
            self?.scheduleScan()
        }
        source.setCancelHandler { close(fd); SeriesWatchBudget.shared.release() }
        watches[path] = Watch(id: identity, source: source)
        source.resume()
        return true
    }
}
