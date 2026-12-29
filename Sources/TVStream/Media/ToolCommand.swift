import Combine
import CryptoKit
import Darwin
import Foundation
import OSLog

enum ToolCommand {
    private static let registry = Registry()
    private static let queue = DispatchQueue.global(qos: .utility)
    typealias LineHandler = @Sendable (String) throws -> Void

    @MainActor
    final class Inactivity: ObservableObject {
        static let shared = Inactivity()
        @Published private(set) var stalled: UUID?
        private var resume: (() -> Void)?

        fileprivate func show(_ id: UUID, wait: @escaping () -> Void) {
            resume = wait
            stalled = id
        }

        fileprivate func clear(_ id: UUID) {
            guard stalled == id else { return }
            stalled = nil
            resume = nil
        }

        func wait() { resume?() }
    }

    struct ActivityClock: Sendable {
        var uptime: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    }

    /// When stdout carries video bytes, return their SHA-256 and read any progress lines from stderr.
    static func run(_ executable: URL, _ arguments: [String], timeout: Double? = nil, hashOutput: Bool = false,
                    inactivityInterval: TimeInterval = 60,
                    clock: ActivityClock = .init(),
                    diskSpace: EncodingDiskSpace? = nil,
                    line: LineHandler? = nil) async throws -> Data {
        try Task.checkCancellation()
        let child = Child(interval: inactivityInterval, uptime: clock.uptime)
        try registry.add(child)
        defer { registry.remove(child) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    continuation.resume(with: Result {
                        try child.execute(executable, arguments, timeout: timeout, hashOutput: hashOutput, diskSpace: diskSpace, line: line)
                    })
                }
            }
        } onCancel: { child.stop() }
    }

    /// Application termination need not wait for an asynchronous cancellation handler to run.
    static func shutdown() { registry.shutdown() }

    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var children: [ObjectIdentifier: Child] = [:]
        private var closing = false

        func add(_ child: Child) throws {
            try lock.withLock {
                guard !closing else { throw CancellationError() }
                children[ObjectIdentifier(child)] = child
            }
        }

        func remove(_ child: Child) {
            lock.withLock { children[ObjectIdentifier(child)] = nil }
        }

        func shutdown() {
            let running = lock.withLock {
                closing = true
                return Array(children.values)
            }
            for child in running { child.stop() }
        }
    }

    private static var runnerURL: URL {
        if Bundle.main.bundleURL.pathExtension == "app" {
            return Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/LumaMediaRunner")
        }
        // SwiftPM places both executables in the same products directory.
        let main = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        return main.deletingLastPathComponent().appendingPathComponent("LumaMediaRunner")
    }

    private final class Child: @unchecked Sendable {
        private let lock = NSLock()
        private let process = Process()
        private var lifetime: FileHandle?
        private var cancelled = false
        private var timedOut = false

        private let id = UUID()
        private let interval: TimeInterval
        private let uptime: @Sendable () -> TimeInterval
        private var activity: TimeInterval
        private var values: [String: Int64] = [:]
        private var stalled = false
        private var resourceError: Error?

        init(interval: TimeInterval, uptime: @escaping @Sendable () -> TimeInterval) {
            self.interval = interval
            self.uptime = uptime
            activity = uptime()
        }

        private func reset() {
            activity = uptime()
            if stalled {
                stalled = false
                DispatchQueue.main.async { [id] in Inactivity.shared.clear(id) }
            }
        }

        private func inspect() {
            lock.withLock {
                guard !cancelled, lifetime != nil, !stalled,
                      uptime() - activity >= interval else { return }
                stalled = true
                DispatchQueue.main.async { [weak self, id] in
                    Inactivity.shared.show(id) { [weak self] in
                        guard let self else { return }
                        self.lock.withLock { self.reset() }
                    }
                }
            }
        }

        private func observe(_ line: String) {
            let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, ["frame", "out_time_us", "total_size"].contains(pair[0]),
                  let value = Int64(pair[1].trimmingCharacters(in: .whitespaces)) else { return }
            let key = String(pair[0])
            lock.withLock {
                if value > (values[key] ?? 0) {
                    values[key] = value
                    reset()
                }
            }
        }

        func stop(timeout: Bool = false) {
            lock.withLock {
                cancelled = true
                timedOut = timedOut || timeout
                try? lifetime?.close()
                lifetime = nil
            }
        }

        func execute(_ tool: URL, _ arguments: [String], timeout: Double?, hashOutput: Bool,
                     diskSpace: EncodingDiskSpace?, line: LineHandler?) throws -> Data {
            let output = Pipe(), errors = Pipe(), owner = Pipe()
            let writer = owner.fileHandleForWriting
            guard fcntl(writer.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0 else {
                throw MediaFailure(L10n.text("Could not start video processing."))
            }
            defer {
                lock.withLock {
                    try? lifetime?.close()
                    lifetime = nil
                }
            }
            try lock.withLock {
                guard !cancelled else { throw CancellationError() }
                lifetime = writer
                process.executableURL = ToolCommand.runnerURL
                process.arguments = [tool.path] + arguments
                process.standardInput = owner
                process.standardOutput = output
                process.standardError = errors
                do { try process.run() }
                catch {
                    RuntimeLog.shared.record("media.tool.launch", code: (error as NSError).code)
                    MediaTools.log.error("Cannot launch \(tool.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .private)")
                    throw MediaFailure(L10n.text("Could not start video processing. Check your LumaCast installation."))
                }
            }
            let deadline = DispatchWorkItem { [weak self] in self?.stop(timeout: true) }
            if let timeout { queue.asyncAfter(deadline: .now() + timeout, execute: deadline) }
            defer { deadline.cancel() }

            let timer = DispatchSource.makeTimerSource(queue: queue)
            let period = max(0.05, min(1, interval / 4))
            timer.schedule(deadline: .now() + period, repeating: period)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                do { try diskSpace?.check() }
                catch {
                    self.lock.withLock { self.resourceError = error }
                    self.stop()
                }
                if timeout == nil { self.inspect() }
            }
            timer.resume()
            defer {
                timer.cancel()
                lock.withLock {
                    cancelled = true
                    reset()
                }
            }
            let report: LineHandler = { [self] text in
                observe(text)
                try line?(text)
            }
            let stderr = ErrorOutput()
            let drained = DispatchGroup()
            queue.async(group: drained) {
                if hashOutput, line != nil {
                    do {
                        _ = try Self.read(errors.fileHandleForReading, diagnostics: true) { text in
                            try stderr.receive(text, progress: report)
                        }
                    } catch {
                        stderr.failure = error
                        self.stop()
                    }
                } else { stderr.read(errors.fileHandleForReading) }
            }
            let stdout = Result {
                if hashOutput { return try hash(output.fileHandleForReading) }
                return try Self.read(output.fileHandleForReading, line: line == nil ? nil : report)
            }
            if case .failure = stdout { stop() }
            process.waitUntilExit()
            drained.wait()

            let (interrupted, expired) = lock.withLock { (cancelled, timedOut) }
            if expired {
                RuntimeLog.shared.record("media.tool.timeout")
                MediaTools.log.error("\(tool.lastPathComponent, privacy: .public) timed out")
                throw MediaFailure(L10n.text("The operation timed out. Try opening the file again."))
            }
            let data = try stdout.get()
            if let failure = stderr.failure { throw failure }
            if let error = lock.withLock({ resourceError }) { throw error }
            if interrupted { throw CancellationError() }
            guard process.terminationStatus == 0 else {
                let detail = String(decoding: stderr.tail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let event: StaticString
                switch tool.lastPathComponent {
                case "ffmpeg": event = "media.ffmpeg.exit"
                case "ffprobe": event = "media.ffprobe.exit"
                default: event = "media.tool.exit"
                }
                RuntimeLog.shared.record(event, code: Int(process.terminationStatus))
                MediaTools.log.error("\(tool.lastPathComponent, privacy: .public) exited with status \(self.process.terminationStatus): \(detail, privacy: .private)")
                throw Self.failure(tool: tool, arguments: arguments, detail: detail)
            }
            return data
        }

        private static func failure(tool: URL, arguments: [String], detail: String) -> Error {
            let diagnostic = detail.lowercased()
            if diagnostic.contains("no space left on device") {
                return MediaFailure(L10n.text("The disk is full. Free up space and try again."))
            }
            if diagnostic.contains("permission denied") || diagnostic.contains("operation not permitted") {
                return MediaFailure(L10n.text("Could not access the file. Choose it again."))
            }
            if diagnostic.contains("no such file or directory") {
                return MediaFailure(L10n.text("The file was not found. Check its location in Finder."))
            }
            if diagnostic.contains("ebml header parsing failed") {
                return MediaFailure(L10n.text("The video header is missing or damaged. Finish downloading the file or choose another copy."))
            }
            if diagnostic.contains("invalid utf-8") && arguments.contains("srt") {
                return MediaFailure(L10n.text("Could not read the subtitles. Save the SRT file in UTF-8."))
            }
            if arguments.contains("-moov_size"), diagnostic.contains("reserved_moov_size is too small") {
                return InsufficientMovieIndex()
            }
            let copyFailures = ["could not find tag for codec", "no wav codec tag", "can't write packet with unknown timestamp",
                                "codec not currently supported in container", "the matroska muxer does not yet support muxing"]
            if arguments.contains("copy"), copyFailures.contains(where: diagnostic.contains) {
                return ContainerCopyUnavailable()
            }
            if arguments.contains("h264_videotoolbox") &&
                (diagnostic.contains("videotoolbox") || diagnostic.contains("compression session")) {
                return MediaFailure(L10n.text("Hardware video encoding is unavailable."), canRetryWithSoftwareEncoder: true)
            }
            if tool.lastPathComponent == "ffprobe" || diagnostic.contains("invalid data found when processing input") {
                return MediaFailure(L10n.text("Could not read the file. Check whether it opens on your Mac."))
            }
            return MediaFailure(L10n.text("Could not prepare the video for the TV. Check whether it opens on your Mac."))
        }

        private func hash(_ handle: FileHandle) throws -> Data {
            defer { try? handle.close() }
            var digest = SHA256()
            var hasBytes = false
            while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: 256 * 1024) }), !chunk.isEmpty {
                hasBytes = true
                lock.withLock { reset() }
                digest.update(data: chunk)
            }
            return hasBytes ? Data(digest.finalize()) : Data()
        }

        private static func read(_ handle: FileHandle, diagnostics: Bool = false, line: LineHandler?) throws -> Data {
            defer { try? handle.close() }
            var data = Data(), pending = Data()
            while true {
                let chunk = autoreleasepool { handle.availableData }
                if chunk.isEmpty { break }
                guard let line else {
                    guard data.count + chunk.count <= 8 * 1024 * 1024 else {
                        throw MediaFailure(L10n.text("The file contains too much metadata to verify."))
                    }
                    data.append(chunk)
                    continue
                }

                // Frame metadata and encoder progress are streamed, retaining only
                // the unfinished line across reads, regardless of the film's length.
                var remainder = chunk[...]
                while !remainder.isEmpty {
                    let end = remainder.firstIndex(of: 10)
                    var body = remainder[..<(end ?? remainder.endIndex)]
                    if pending.count + body.count > 64 * 1024 {
                        guard diagnostics else { throw MediaFailure(L10n.text("Could not verify the frame because it contains too much metadata.")) }
                        // A long diagnostic can be truncated. Metadata records must stay intact.
                        pending = Data(pending.suffix(max(0, 8192 - body.count)))
                        body = body.suffix(8192)
                    }
                    if pending.isEmpty, end != nil {
                        try line(String(decoding: body, as: UTF8.self))
                    } else {
                        pending.append(body)
                        if end != nil {
                            try line(String(decoding: pending, as: UTF8.self))
                            pending.removeAll(keepingCapacity: true)
                        }
                    }
                    guard let end else { break }
                    remainder = remainder[remainder.index(after: end)...]
                }
            }
            if let line, !pending.isEmpty { try line(String(decoding: pending, as: UTF8.self)) }
            return data
        }
    }

    /// Capture the last diagnostic, even when a corrupt input fills stderr.
    private final class ErrorOutput: @unchecked Sendable {
        var tail = Data()
        var failure: Error?

        func receive(_ text: String, progress: LineHandler) throws {
            // FFmpeg's machine-readable progress consists of key=value lines.
            if let equals = text.firstIndex(of: "="), equals != text.startIndex,
               text[..<equals].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) {
                try progress(text)
            } else {
                var message = Data(text.utf8)
                message.append(10)
                append(message)
            }
        }

        private func append(_ chunk: Data) {
            let limit = 8 * 1024
            if chunk.count >= limit {
                tail = Data(chunk.suffix(limit))
            } else {
                tail.removeFirst(max(0, tail.count + chunk.count - limit))
                tail.append(chunk)
            }
        }

        func read(_ handle: FileHandle) {
            defer { try? handle.close() }
            while true {
                let chunk = autoreleasepool { handle.availableData }
                if chunk.isEmpty { return }
                append(chunk)
            }
        }
    }
}
