import AppKit
import Darwin

@main @MainActor
struct PowerChecks {
    private static let required = ["PreventUserIdleDisplaySleep", "PreventUserIdleSystemSleep"]
    private static let launch = Notification(name: NSApplication.willFinishLaunchingNotification)
    private static let quit = Notification(name: NSApplication.willTerminateNotification)

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { self.errorDescription = message }
    }

    private static func assertions(for pid: Int32) throws -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g", "assertions"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure("pmset could not read power assertions") }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        return lines.filter { $0.contains("pid \(pid)(") }.compactMap { line in
            required.first { line.contains(" \($0) ") }
        }.sorted()
    }

    private static func check(_ pid: Int32, expecting wanted: [String], during state: String) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        while true {
            let actual = try assertions(for: pid)
            if actual == wanted { return }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw Failure("\(state): expected \(wanted), got \(actual)")
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    static func main() {
        do {
            guard let scratch = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] else {
                throw Failure("Run with scripts/test-power.sh")
            }
            let home = URL(fileURLWithPath: scratch, isDirectory: true)
            let expected = home.appendingPathComponent("Library/Application Support").resolvingSymlinksInPath()
            let actual = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            guard actual?.resolvingSymlinksInPath().path == expected.path,
                  Bundle.main.bundleIdentifier == "local.lumacast.qa.PowerChecks" else {
                throw Failure("Disposable home and app identity expected")
            }
            let delegate = LumaCastDelegate()
            let deadline = Date().addingTimeInterval(5)
            while delegate.store.restoring && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            guard !delegate.store.restoring else { throw Failure("Library restoration timed out") }
            let pid = ProcessInfo.processInfo.processIdentifier
            if CommandLine.arguments.contains("--compete") {
                guard delegate.store.persistence.inUseByAnotherInstance, !delegate.store.persistence.canSave,
                      delegate.store.persistence.ownerPID == getppid() else { throw Failure("The second writer was not excluded") }
                delegate.applicationWillFinishLaunching(launch)
                try check(pid, expecting: [], during: "competing launch")
                _ = delegate.store.createFolder(named: "Competing change")
                delegate.store.persist()
                delegate.store.shutdown()
                return
            }
            if CommandLine.arguments.contains("--hold") {
                guard delegate.store.preferences.keepAwake == .whileStreaming else { throw Failure("Power preference lost on relaunch") }
                delegate.applicationWillFinishLaunching(launch)
                try check(pid, expecting: [], during: "relaunch with streaming-only preference")
                delegate.store.phase = .playing
                withExtendedLifetime(delegate) { _ = readLine() }
                return
            }
            try check(pid, expecting: [], during: "before launch")
            _ = delegate.store.createFolder(named: "Original")
            delegate.store.persist()
            delegate.store.persistence.finishWrites()
            let second = Process()
            second.executableURL = Bundle.main.executableURL
            second.arguments = ["--compete"]
            try second.run()
            second.waitUntilExit()
            guard second.terminationStatus == 0 else { throw Failure("Competing process bypassed the writer lock") }
            delegate.applicationWillFinishLaunching(launch)
            try check(pid, expecting: required, during: "idle")
            delegate.applicationWillFinishLaunching(launch)
            try check(pid, expecting: required, during: "repeated launch")
            delegate.store.phase = .playing
            try check(pid, expecting: required, during: "playing")
            delegate.store.phase = .paused
            let callbacks: NSApplicationDelegate = delegate
            callbacks.applicationDidResignActive?(Notification(name: NSApplication.didResignActiveNotification))
            Thread.sleep(forTimeInterval: 8)
            try check(pid, expecting: required, during: "paused and inactive")
            delegate.store.preferences.keepAwake = .whileStreaming
            try check(pid, expecting: [], during: "switch to streaming-only while paused")
            delegate.store.phase = .reconnecting
            try check(pid, expecting: [], during: "reconnecting a paused session")
            for phase in [PlaybackPhase.preparing, .buffering, .playing, .reconnecting] {
                delegate.store.phase = phase
                try check(pid, expecting: required, during: "streaming-only: \(phase.rawValue)")
            }
            delegate.store.preferences.keepAwake = .system
            try check(pid, expecting: [], during: "switch to system policy while reconnecting")
            delegate.store.phase = .playing
            try check(pid, expecting: [], during: "system policy while playing")
            delegate.store.preferences.keepAwake = .whileStreaming
            try check(pid, expecting: required, during: "switch to streaming-only while playing")
            for phase in [PlaybackPhase.paused, .ended, .idle, .awaitingDevice, .failed] {
                delegate.store.phase = .playing
                delegate.store.phase = phase
                try check(pid, expecting: [], during: "streaming-only: \(phase.rawValue)")
            }
            delegate.store.phase = .buffering
            try check(pid, expecting: required, during: "buffering before quitting")
            guard !FileManager.default.fileExists(atPath: RemuxWorkspace.base.path) else {
                throw Failure("An idle application delegate created a media workspace without a media job")
            }
            guard delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared) else {
                throw Failure("Closing the last window should terminate the app")
            }
            delegate.applicationWillTerminate(quit)
            try check(pid, expecting: [], during: "normal termination")
            delegate.applicationWillTerminate(quit)
            try check(pid, expecting: [], during: "repeated termination")

            let child = Process()
            child.executableURL = Bundle.main.executableURL
            child.arguments = ["--hold"]
            let input = Pipe()
            child.standardInput = input
            try child.run()
            defer {
                if child.isRunning { child.terminate() }
                child.waitUntilExit()
            }
            try check(child.processIdentifier, expecting: required, during: "child holding assertions")
            guard kill(child.processIdentifier, SIGKILL) == 0 else { throw Failure("Could not stop test child") }
            child.waitUntilExit()
            try check(child.processIdentifier, expecting: [], during: "forced termination")
            let next = PlayerStore()
            guard next.persistence.canSave, next.folders.map(\.name) == ["Original"] else {
                throw Failure("Writer recovery after forced termination or change isolation failed")
            }
            next.shutdown()
            print("PASS exclusive library writer across independent processes and automatic release on forced exit")
            print("PASS all three power policies, live changes, reconnect, persistence and assertion release on exit")
        } catch {
            FileHandle.standardError.write(Data("FAIL \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
