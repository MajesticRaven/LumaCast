import Darwin
import Foundation
import OSLog

extension MediaTools {
    static let log = Logger(subsystem: "local.lumacast.player", category: "media")

    // Only self-contained local media is accepted; no network or playlist demuxers.
    static let inputFlags = ["-protocol_whitelist", "file,pipe", "-format_whitelist",
        "asf,avi,av1,flv,h264,hevc,matroska,webm,mov,mp4,m4a,3gp,3g2,mj2,mpeg,mpegts,mpegtsraw,mpegvideo,ogg,rm,vc1,nut,wtv,mxf,gxf,ivf,m4v,obu,dv,srt,ass"]

    static func executable(_ name: String) throws -> URL {
        var candidates: [URL] = []
        if let resources = Bundle.main.resourceURL {
            candidates += [resources.appendingPathComponent("Tools/" + name), resources.appendingPathComponent(name)]
        }
        // Development builds launched via SwiftPM have no app resources.
        if Bundle.main.bundleURL.pathExtension != "app" {
            candidates += ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"].map {
                URL(fileURLWithPath: $0).appendingPathComponent(name)
            }
        }
        guard let tool = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            RuntimeLog.shared.record("media.tool.missing")
            log.error("Missing media executable: \(name, privacy: .public)")
            throw MediaFailure(L10n.text("A video processing component is missing. Reinstall LumaCast."))
        }
        return tool
    }
}

final class RemuxWorkspace: @unchecked Sendable {
    private static let shared = RemuxWorkspace()
    static let base: URL = {
        #if LUMACAST_MEDIA_TEST
        // All media harnesses are built inside a unique disposable directory.
        // Darwin may return the account's usual temporary directory despite TMPDIR.
        let bundle = Bundle.main
        precondition(bundle.bundleIdentifier?.hasPrefix("local.lumacast.qa.") == true && bundle.bundleURL.pathExtension == "app")
        let directory = bundle.bundleURL.deletingLastPathComponent()
        #else
        let directory = FileManager.default.temporaryDirectory
        #endif
        return directory.appendingPathComponent("TVStream-Remux", isDirectory: true)
    }()
    private let lock = NSLock()
    private var current: URL?
    private var lease: Int32 = -1
    private var closing = false

    static var root: Result<URL, Error> { Result { try shared.activeDirectory() } }

    private static func directoryFD(_ url: URL) -> Int32 {
        open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    }

    private static func acquireBase(create: Bool) throws -> Int32 {
        let base = self.base
        if create, mkdir(base.path, 0o700) != 0, errno != EEXIST {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let fd = directoryFD(base)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_uid == geteuid(),
              status.st_mode & 0o022 == 0, flock(fd, LOCK_EX) == 0 else {
            close(fd)
            throw POSIXError(.EACCES)
        }
        return fd
    }

    private func activeDirectory() throws -> URL {
        try lock.withLock {
            guard !closing else { throw CancellationError() }
            if let current { return current }
            // Serializing creation and cleanup closes the mkdir-to-flock race
            // even if this instance is killed between those operations.
            let baseLock = try Self.acquireBase(create: true)
            defer { close(baseLock) }
            let run = Self.base.appendingPathComponent("run_" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: run, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let fd = Self.directoryFD(run)
            guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                if fd >= 0 { close(fd) }
                try? FileManager.default.removeItem(at: run)
                throw POSIXError(.EIO)
            }
            lease = fd
            current = run
            return run
        }
    }

    /// Avoid creating a workspace or a process at startup if there is nothing to reclaim.
    static func cleanAbandonedRuns() {
        guard let baseLock = try? acquireBase(create: false) else { return }
        defer { close(baseLock) }
        let fm = FileManager.default
        guard let candidates = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) else { return }
        for candidate in candidates {
            let parts = candidate.lastPathComponent.split(separator: "_", maxSplits: 1)
            guard parts.count == 2, UUID(uuidString: String(parts[1])) != nil else { continue }
            if parts[0] != "run" {
                // Older releases held no lease. A possibly live legacy PID must keep its files.
                guard let pid = Int32(parts[0]), pid > 0, kill(pid, 0) == -1, errno == ESRCH else { continue }
            }
            let fd = directoryFD(candidate)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var status = stat()
            if fstat(fd, &status) == 0, status.st_uid == geteuid(), flock(fd, LOCK_EX | LOCK_NB) == 0 {
                try? fm.removeItem(at: candidate)
            }
        }
    }

    static func directory() throws -> URL {
        let directory = try shared.activeDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }

    static func shutdown() {
        shared.lock.withLock {
            shared.closing = true
            if let run = shared.current { try? FileManager.default.removeItem(at: run) }
            if shared.lease >= 0 { close(shared.lease) }
            shared.current = nil
            shared.lease = -1
        }
    }
}
