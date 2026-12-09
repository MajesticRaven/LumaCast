import Darwin
import Foundation

@main
struct ToolLifecycleChecks {
    struct Failed: LocalizedError {
        let message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failed(message) }
    }

    static func wait(for message: String, until condition: () -> Bool) async throws {
        let end = ProcessInfo.processInfo.systemUptime + 8
        while !condition() {
            guard ProcessInfo.processInfo.systemUptime < end else { throw Failed("Timed out: " + message) }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    static func launch(_ mode: String, in scratch: URL) throws -> Process {
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = [mode, scratch.path]
        try process.run()
        return process
    }

    static func worker(in scratch: URL) async throws {
        let root = try RemuxWorkspace.root.get()
        let work = try RemuxWorkspace.directory()
        try root.path.write(to: scratch.appendingPathComponent("worker-root"), atomically: true, encoding: .utf8)
        let ffmpeg = try MediaTools.executable("ffmpeg")
        let pidFile = scratch.appendingPathComponent("pids")
        let progress = scratch.appendingPathComponent("ffmpeg-progress")
        // exec keeps the PID written by this fixture. FFmpeg writes the first
        // progress report to a file, proving the shell has already been replaced.
        // Its steady-state stdout/stderr are silent: closing those pipes alone
        // cannot interrupt this real-time encode.
        let script = #"printf '%s\n%s\n' "$$" "$PPID" > "$1"; shift; exec "$@""#
        let args = ["-c", script, "test", pidFile.path, ffmpeg.path,
                    "-nostdin", "-nostats", "-loglevel", "quiet", "-progress", progress.path,
                    "-re", "-f", "lavfi", "-i", "testsrc2=size=96x64:rate=10", "-t", "90",
                    "-c:v", "mpeg4", "-f", "mpegts", work.appendingPathComponent("output.ts").path]
        _ = try await ToolCommand.run(URL(fileURLWithPath: "/bin/sh"), args)
    }

    static func check(in scratch: URL) async throws {
        let fm = FileManager.default
        let base = scratch.appendingPathComponent("TVStream-Remux", isDirectory: true)
        try require(RemuxWorkspace.base.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path ==
                    scratch.resolvingSymlinksInPath().standardizedFileURL.path && RemuxWorkspace.base.lastPathComponent == base.lastPathComponent,
                    "Media workspace must be inside the disposable test directory")
        try require(!fm.fileExists(atPath: base.path), "Expected an empty test workspace before launch")
        let firstLaunch = try launch("clean", in: scratch)
        firstLaunch.waitUntilExit()
        try require(firstLaunch.terminationStatus == 0 && !fm.fileExists(atPath: base.path),
                    "An idle launch created a media workspace")
        let liveRun = try RemuxWorkspace.root.get()
        defer { RemuxWorkspace.shutdown() }
        let worker = try launch("worker", in: scratch)
        defer { if worker.isRunning { kill(worker.processIdentifier, SIGKILL); worker.waitUntilExit() } }
        let progress = scratch.appendingPathComponent("ffmpeg-progress")
        try await wait(for: "bundled FFmpeg progress") {
            (try? String(contentsOf: progress, encoding: .utf8).contains("progress=continue")) == true
        }
        let pids = try String(contentsOf: scratch.appendingPathComponent("pids"), encoding: .utf8)
            .split(separator: "\n").compactMap { Int32($0) }
        try require(pids.count == 2 && pids.allSatisfy { $0 > 1 && kill($0, 0) == 0 }, "Missing live FFmpeg or runner")
        let staleRun = try String(contentsOf: scratch.appendingPathComponent("worker-root"), encoding: .utf8)
        try require(kill(worker.processIdentifier, SIGKILL) == 0, "Cannot kill test worker")
        worker.waitUntilExit()
        // If a regression leaves this particular encoder running, it has a hard
        // 90-second limit and can only write into the test's temporary directory.
        for pid in pids {
            try await wait(for: "exit of child PID \(pid)") { kill(pid, 0) < 0 && errno == ESRCH }
        }
        print("PASS bundled FFmpeg and its runner exit when the test app receives SIGKILL")

        let unrelated = scratch.appendingPathComponent("unrelated")
        try fm.createDirectory(at: unrelated, withIntermediateDirectories: false)
        let link = base.appendingPathComponent("run_" + UUID().uuidString)
        try fm.createSymbolicLink(at: link, withDestinationURL: unrelated)
        let legacyLive = base.appendingPathComponent("\(getpid())_\(UUID())")
        let legacyDead = base.appendingPathComponent("\(worker.processIdentifier)_\(UUID())")
        for url in [legacyLive, legacyDead] { try fm.createDirectory(at: url, withIntermediateDirectories: false) }
        let cleanup = try launch("clean", in: scratch)
        cleanup.waitUntilExit()
        try require(cleanup.terminationStatus == 0 && !fm.fileExists(atPath: staleRun) && !fm.fileExists(atPath: legacyDead.path),
                    "Cleanup did not reclaim abandoned runs")
        try require(fm.fileExists(atPath: liveRun.path) && fm.fileExists(atPath: legacyLive.path) &&
                    fm.fileExists(atPath: unrelated.path) && (try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil,
                    "Cleanup touched a live run or unrelated path")
        print("PASS startup cleanup reclaims abandoned runs and preserves live sessions, legacy runs and unrelated files")
    }

    static func main() async {
        do {
            guard CommandLine.arguments.count == 3 else { throw Failed("Missing test arguments") }
            let scratch = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            switch CommandLine.arguments[1] {
            case "worker": try await worker(in: scratch)
            case "clean": RemuxWorkspace.cleanAbandonedRuns()
            case "check": try await check(in: scratch)
            default: throw Failed("Unknown test mode")
            }
        } catch {
            FileHandle.standardError.write(Data(("FAIL: " + error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}
