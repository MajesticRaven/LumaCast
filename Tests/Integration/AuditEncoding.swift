import Combine
import Foundation
import os

@main
extension Audit {
    static func main() async {
        await run {
            try await inactivity()
            try await stallThreshold()
            try await failedMovie()
            try await reserveThreshold()
            try await capacity()
        }
    }

    private static let shell = URL(fileURLWithPath: "/bin/sh")

    private static func inactivity() async throws {
        let prompt = ToolCommand.Inactivity.shared
        // FFmpeg 7.1 fftools/ffmpeg.c print_report emits integer counters or N/A.
        // Changing unrelated metadata and malformed counters cannot re-arm idle time.
        let invalid = """
        n=0
        while :; do
          n=$((n+1))
          echo frame=
          echo frame=$n.5
          echo out_time_us=N/A
          echo out_time_us=9223372036854775808
          echo total_size=N/A
          echo total_size=${n}bytes
          echo unknown_counter=$n
          echo speed=${n}x
          echo fps=bad$n
          echo dup_frames=$n
          if [ -f "$1.resume" ]; then echo frame=1; fi
          echo progress=continue
          sleep 0.05
        done
        """
        let jobs = [
            ("silent", "exec sleep 12"),
            ("repeated", "while :; do echo frame=1; sleep 0.05; done"),
            ("malformed", invalid),
            ("missing-key", "n=0; while :; do n=$((n+1)); echo =frame=$n; sleep 0.05; done")
        ]
        for (mode, script) in jobs {
            let pid = directory.appendingPathComponent(mode)
            let worker = Task {
                try await ToolCommand.run(shell, ["-c", "echo $$ > \"$1\"; " + script, "fixture", pid.path],
                                          inactivityInterval: 0.35, line: { _ in })
            }
            defer { worker.cancel() }
            try await wait("first stall for \(mode)", seconds: 4) { prompt.stalled != nil }
            let child = try String(contentsOf: pid, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let process = Int32(child), process > 1, kill(process, 0) == 0 else { throw Failure("Expected running child") }
            let start = ProcessInfo.processInfo.systemUptime
            prompt.wait()
            try await wait("Wait clears warning") { prompt.stalled == nil }
            try await wait("Wait re-arms") { prompt.stalled != nil }
            try require(ProcessInfo.processInfo.systemUptime - start >= 0.3, "Wait did not reset deadline")
            if mode == "malformed" {
                _ = try file(mode + ".resume")
                try await wait("Valid frame clears stall in same process") { prompt.stalled == nil }
                try await wait("Repeated frame stalls again despite metadata") { prompt.stalled != nil }
            }
            worker.cancel()
            do { _ = try await worker.value; throw Failure("Stalled command survived cancellation") }
            catch is CancellationError {}
            try await wait("Cancelled child exited and prompt cleared") {
                kill(process, 0) < 0 && errno == ESRCH && prompt.stalled == nil
            }
        }
        let script = try file("encoder", bytes: Data("#!/bin/sh\nfor path do :; done\necho partial > \"$path\"\nexec sleep 12\n".utf8))
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let output = directory.appendingPathComponent("partial.mp4")
        let encode = Task {
            try await MediaTools.encodeMovie(script, arguments: [], output: output, indexReservation: nil, duration: 1)
        }
        try await wait("partial movie") { files.fileExists(atPath: output.path) }
        encode.cancel()
        do { _ = try await encode.value; throw Failure("Cancelled encode succeeded") }
        catch is CancellationError {}
        try require(!files.fileExists(atPath: output.path), "Partial movie left on disk")
        var warnings = 0
        let observation = prompt.$stalled.sink { if $0 != nil { warnings += 1 } }
        for field in ["frame", "out_time_us", "total_size"] {
            let slow = """
            for n in 1 2 3 4 5 6 7 8; do
              echo \(field)=$n
              echo bitrate=N/A
              echo speed=0.1x
              echo progress=continue
              sleep 0.12
            done
            echo progress=end
            """
            _ = try await ToolCommand.run(shell, ["-c", slow], inactivityInterval: 0.45, line: { _ in })
            try require(warnings == 0, "Slow advancing \(field) raised inactivity")
        }
        observation.cancel()
        print("PASS LC-14 silence, repeated and malformed progress stall, Wait re-arms, cancellation reaps children and removes movie, frame/time/size retries succeed")
    }

    private static func capacity() async throws {
        typealias Disk = EncodingDiskSpace
        let mib: Int64 = 1_048_576
        let source = 1000 * mib
        let estimate = Disk.estimate(source: source)
        try require(estimate == 1021 * mib && Disk.reserve == 256 * mib, "Wrong remux overhead or reserve")
        try require(Disk.estimate(source: source, fraction: 0.25) == 256 * mib, "Seek window estimate")
        try require(Disk.estimate(source: 0) == 0 && Disk.estimate(source: .max) == .max, "Unknown or overflowing size")
        let smaller = Disk.estimate(source: source, duration: 100, bitrate: 8_000_000)
        let growth = Disk.estimate(source: source, duration: 1200, bitrate: 10_000_000)
        try require(smaller < source && growth > source, "Bitrate ignored")
        try require(try Disk.spare(available: smaller + Disk.reserve, estimatedOutputBytes: smaller) == 0,
                    "Exact fit was rejected")
        for (available, estimate) in [(source + 100 * mib, estimate), (Disk.reserve - 1, 0),
                                      (smaller + Disk.reserve - 1, smaller), (Int64.max, Int64.max)] {
            do {
                _ = try Disk.spare(available: available, estimatedOutputBytes: estimate)
                throw Failure("Insufficient capacity was accepted")
            } catch let failure as MediaFailure {
                let need = min(estimate, Int64.max - Disk.reserve) + Disk.reserve
                for value in [need, available] {
                    let display = value.formatted(.byteCount(style: .file).locale(InterfaceLanguage.active.locale))
                    try require(failure.localizedDescription.contains(display), "Missing space estimate or available bytes")
                }
            }
        }
        let marker = directory.appendingPathComponent("unexpected")
        do {
            _ = try await MediaTools.encodeMovie(shell, arguments: [], output: marker, indexReservation: nil,
                                                 estimatedOutputBytes: .max, duration: 0)
            throw Failure("Impossible encode started")
        } catch let failure as MediaFailure {
            let need = Int64.max.formatted(.byteCount(style: .file).locale(InterfaceLanguage.active.locale))
            try require(failure.localizedDescription.contains(need) && !files.fileExists(atPath: marker.path), "Preflight missed")
        }
        let volume = try folder("gone")
        let operation = Task {
            try await ToolCommand.run(shell, ["-c", "exec sleep 8"], inactivityInterval: 0.4,
                                      diskSpace: Disk(directory: volume))
        }
        try await Task.sleep(for: .milliseconds(200))
        try files.removeItem(at: volume)
        do { _ = try await operation.value; throw Failure("Silent job ignored missing volume") }
        catch let failure as CocoaError {
            try require(failure.code == .fileReadNoSuchFile || failure.code == .fileNoSuchFile, "Unexpected volume error")
        }
        print("PASS LC-15 remux 1000 MiB needs 1277 MiB, seek 256 MiB plus reserve, bitrate, exact fit, overflow and lost volume")
    }
}

extension Audit {
    private static func stallThreshold() async throws {
        let prompt = ToolCommand.Inactivity.shared
        for threshold in [0.4, 0.401] {
            let time = OSAllocatedUnfairLock(initialState: (now: 0.0, samples: 0))
            let clock = ToolCommand.ActivityClock {
                time.withLock {
                    $0.samples += 1
                    return $0.now
                }
            }
            let work = Task {
                try await ToolCommand.run(shell, ["-c", "exec sleep 12"], inactivityInterval: 0.4, clock: clock, line: { _ in })
            }
            defer { work.cancel() }
            try await wait("first idle timer tick") { time.withLock { $0.samples >= 2 } }
            for attempt in 0...1 {
                let prior = time.withLock {
                    $0.now = Double(attempt) * threshold + 0.399
                    return $0.samples
                }
                try await wait("tick before stall") { time.withLock { $0.samples > prior } }
                try require(prompt.stalled == nil, "Early stall after \(attempt) waits")
                time.withLock { $0.now = Double(attempt + 1) * threshold }
                try await wait("stall after \(threshold)s", seconds: 2) { prompt.stalled != nil }
                if attempt == 0 {
                    prompt.wait()
                    try await wait("prompt cleared after Wait") { prompt.stalled == nil }
                }
            }
            work.cancel()
            do { _ = try await work.value; throw Failure("Cancelled timer job returned") }
            catch is CancellationError {}
            try await wait("threshold cleanup") { prompt.stalled == nil }
        }
        print("Inactivity before, at and after interval, including Wait reset")
    }

    private static func encoder(_ name: String, _ body: String) throws -> URL {
        let script = try file(name, bytes: Data(("#!/bin/sh\nfor path do :; done\n" + body + "\n").utf8))
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }

    private static func failedMovie() async throws {
        let root = try folder("writes")
        let writer = try encoder("write", "echo ready > \"$path\"")
        let failed = try encoder("partial", "echo partial > \"$path\"; exit 9")
        let empty = try encoder("empty", "exit 0")
        let runner = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/LumaMediaRunner")
        let held = directory.appendingPathComponent("held-runner")
        let launchError = L10n.text("Could not start video processing. Check your LumaCast installation.")
        let movieError = L10n.text("Could not prepare the video for the TV. Check whether it opens on your Mac.")
        for (tool, expected) in [(writer, launchError), (failed, movieError), (empty, movieError)] {
            let output = try file("movie.mp4", in: root)
            if tool == writer { try files.moveItem(at: runner, to: held) }
            do {
                _ = try await MediaTools.encodeMovie(tool, arguments: [], output: output, indexReservation: nil, duration: 1)
                throw Failure("Movie fault was ignored")
            } catch let failure as MediaFailure {
                try require(failure.localizedDescription == expected, "Unexpected child error: \(failure.localizedDescription)")
            }
            if tool == writer { try files.moveItem(at: held, to: runner) }
            try require(try Data(contentsOf: output) == Data([1]) && files.contentsOfDirectory(atPath: root.path) == ["movie.mp4"],
                        "Child failure exposed partial movie")
            _ = try await MediaTools.encodeMovie(writer, arguments: [], output: output, indexReservation: nil, duration: 1)
            try require(try Data(contentsOf: output) == Data("ready\n".utf8), "Movie retry failed")
        }
        print("Runner launch, child exit and missing output errors, old movie preserved and replacement retried")
    }

    private static func reserveThreshold() async throws {
        let writer = try encoder("slow-output", "echo complete > \"$path\"; sleep 1.3")
        let estimate: Int64 = 10_000_000
        let reserve = EncodingDiskSpace.reserve
        for runtime in [false, true] {
            for delta: Int64 in [-1, 0, 1] {
                let calls = OSAllocatedUnfairLock(initialState: 0)
                let need = runtime ? reserve : reserve + estimate
                let available = need + delta
                let output = directory.appendingPathComponent("disk-\(runtime)-\(delta).mp4")
                do {
                    _ = try await MediaTools.encodeMovie(writer, arguments: [], output: output, indexReservation: nil,
                                                         estimatedOutputBytes: estimate, duration: 1, availableBytes: {
                        calls.withLock {
                            $0 += 1
                            return runtime && $0 == 1 ? reserve + estimate : available
                        }
                    })
                    try require(delta >= 0 && calls.withLock { $0 >= 3 }, "Capacity accepted or missed runtime check")
                } catch let failure as MediaFailure {
                    let required = need.formatted(.byteCount(style: .file).locale(InterfaceLanguage.active.locale))
                    let free = available.formatted(.byteCount(style: .file).locale(InterfaceLanguage.active.locale))
                    let warning = L10n.text("Free up disk space. About \(required) is needed including the reserve. Available space is \(free).")
                    try require(delta == -1 && failure.localizedDescription == warning && !files.fileExists(atPath: output.path) &&
                                calls.withLock { $0 == (runtime ? 2 : 1) }, "Wrong disk error, publication or check phase")
                    _ = try await MediaTools.encodeMovie(writer, arguments: [], output: output, indexReservation: nil,
                                                         estimatedOutputBytes: estimate, duration: 1,
                                                         availableBytes: { reserve + estimate })
                }
                try require(try Data(contentsOf: output) == Data("complete\n".utf8), "Incorrect output after disk check")
            }
        }
        print("Movie preflight and runtime at required capacity minus one, exact and plus one byte with retry")
    }
}
