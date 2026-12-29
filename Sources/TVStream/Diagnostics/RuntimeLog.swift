import Darwin
import Foundation
import OSLog

/// Only fixed event names and numbers cross the boundary into the on-disk log.
final class RuntimeLog: @unchecked Sendable {
    private static let home = FileManager.default.homeDirectoryForCurrentUser
    static let shared = RuntimeLog(directory: home
        .appendingPathComponent("Library/Logs/LumaCast", isDirectory: true))

    private let directory: URL
    private let maxBytes: Int
    private let queue = DispatchQueue(label: "local.lumacast.player.diagnostics", qos: .utility)
    // Accessed only on queue.
    private var started = false
    private var failure: Int32?

    init(directory: URL, maxBytes: Int = 262_144) {
        self.directory = directory
        self.maxBytes = maxBytes
    }

    func start() {
        let now = Date()
        queue.async { [self] in
            guard !started else { return }
            started = true
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
            write(now, "INFO session.start version=\(version) build=\(build)")
        }
    }

    func record(_ event: StaticString, code: Int? = nil, file: StaticString = #fileID, line: UInt = #line) {
        let now = Date()
        queue.async { [self] in
            guard started else { return }
            let source = String(describing: file).split(separator: "/").last ?? "?"
            let detail = code.map { " code=\($0)" } ?? ""
            write(now, "ERROR \(event)\(detail) \(source):\(line)")
        }
    }

    @discardableResult
    func flush() -> Int32? {
        queue.sync {
            defer { failure = nil }
            return failure
        }
    }

    private func write(_ time: Date, _ message: String) {
        let bytes = Data("\(time.ISO8601Format()) \(message)\n".utf8)
        do {
            try append(bytes)
        } catch {
            guard failure == nil else { return }
            let code = (error as NSError).code
            failure = Int32(clamping: code)
            Logger(subsystem: "local.lumacast.player", category: "diagnostics")
                .error("Could not write runtime log, code=\(code)")
        }
    }

    // Open each child relative to its verified parent, including Library and Logs.
    private func openDirectory() throws -> Int32 {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let path = directory.pathComponents
        let root = path.starts(with: Self.home.pathComponents) ? Self.home : URL(fileURLWithPath: "/")
        var parent = open(root.path, flags)
        guard parent >= 0 else { throw posixError() }
        for component in path.dropFirst(root.pathComponents.count) {
            let current = parent
            defer { close(current) }
            var child = openat(parent, component, flags)
            if child < 0 && errno == ENOENT {
                if mkdirat(parent, component, 0o700) != 0 && errno != EEXIST { throw posixError() }
                child = openat(parent, component, flags)
            }
            guard child >= 0 else { throw posixError() }
            parent = child
        }
        return parent
    }

    private func append(_ bytes: Data) throws {
        guard bytes.count <= maxBytes else { throw POSIXError(.EFBIG) }
        let folder = try openDirectory()
        defer { close(folder) }

        let fd = openat(folder, "errors.log", O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            guard errno == ENOENT else { throw posixError() }
            return try publish(bytes, in: folder, replacing: false)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw POSIXError(.EPERM) }

        let size = Int(info.st_size)
        let overflow = size > maxBytes - bytes.count
        // A short write can also prevent rollback. Stage the bounded file even for
        // normal appends, retaining only complete lines after an interrupted run.
        let keep = overflow ? min(size / 2, maxBytes / 2, maxBytes - bytes.count) : size
        var tail = Data(count: overflow ? keep + 1 : keep)
        let offset = info.st_size - off_t(tail.count)
        let count = tail.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, offset) }
        guard count >= 0 else { throw posixError() }
        guard count == tail.count else { throw POSIXError(.EIO) }
        let start = overflow ? (tail.firstIndex(of: 10).map { $0 + 1 } ?? tail.endIndex) : 0
        let end = tail[start...].lastIndex(of: 10).map { $0 + 1 } ?? start
        try publish(tail[start..<end] + bytes, in: folder, replacing: true)
    }

    private func publish(_ replacement: Data, in folder: Int32, replacing: Bool) throws {
        let temp = ".errors-\(UUID().uuidString)"
        let output = openat(folder, temp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw posixError() }
        defer { unlinkat(folder, temp, 0) }
        let written = replacement.withUnsafeBytes { Darwin.write(output, $0.baseAddress, $0.count) }
        let writeError = written < 0 ? posixError() : nil
        let closed = close(output)
        if let writeError { throw writeError }
        guard written == replacement.count else { throw POSIXError(.EIO) }
        guard closed == 0 else { throw posixError() }
        let flags = replacing ? 0 : UInt32(RENAME_EXCL)
        guard renameatx_np(folder, temp, folder, "errors.log", flags) == 0 else { throw posixError() }
    }

    private func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
