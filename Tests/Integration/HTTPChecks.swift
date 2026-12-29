import Darwin
import Foundation
import os

private struct CheckFailure: LocalizedError {
    let detail: String
    init(_ detail: String) { self.detail = detail }
    var errorDescription: String? { detail }
}

@main
private enum HTTPChecks {
    static func main() async {
        UserDefaults.standard.register(defaults: [InterfaceLanguage.preferenceKey: InterfaceLanguage.russian.rawValue])
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data("FAIL: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    static func expect(_ result: Bool, _ description: String) throws {
        if !result { throw CheckFailure(description) }
    }

    static func run() async throws {
        try await checkSharedTimeSeek()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("видео 01.mkv")
        // More than two server chunks. Every position has a deterministic expected byte.
        let expected = Data((0..<(512 * 1024 + 97)).map { UInt8($0 % 251) })
        try expected.write(to: file)
        let media = try PublishedMovie(file: file, mimeType: "video/x-matroska", duration: 12.5, id: UUID())
        let length = Int64(expected.count)
        try expect(media.length == length && media.durationMilliseconds == 12_500, "File metadata")
        func plan(_ method: String = "GET", _ headers: [String] = [], path: String? = nil) -> HTTPMediaResponse {
            let lines = ["\(method) \(path ?? media.path) HTTP/1.1", "Host: example.local"] + headers
            return HTTPMediaResponse.plan(for: media, header: lines.joined(separator: "\r\n"))
        }

        try expect(plan("GET", ["Range: bytes=0-1"]).permitsConnectionReuse, "Repeated HTTP/1.1 ranges can reuse TCP")
        try expect(!plan("GET", ["Connection: close"]).permitsConnectionReuse, "Explicit close")
        try expect(!plan("GET", ["Content-Length: 4"]).permitsConnectionReuse &&
                   !plan("GET", ["Transfer-Encoding: chunked"]).permitsConnectionReuse, "No reuse with unread request data")
        let oldRequest = "HEAD \(media.path) HTTP/1.0"
        try expect(!HTTPMediaResponse.plan(for: media, header: oldRequest).permitsConnectionReuse &&
                   HTTPMediaResponse.plan(for: media, header: oldRequest + "\r\nConnection: Keep-Alive").permitsConnectionReuse,
                   "HTTP/1.0 requires an explicit opt-in")

        let ranges: [(String, String, Int64, Int64)] = [
            ("bytes=0-0", "206", 0, 1),
            ("bytes=17-20", "206", 17, 4),
            ("bytes=17-", "206", 17, length - 17),
            ("bytes=-100", "206", length - 100, 100),
            ("bytes=-0000000000000000000000002", "206", length - 2, 2),
            ("bytes=2-9999999999999999999999999999", "206", 2, length - 2),
            ("bytes=-9999999999999999999999999999", "206", 0, length),
            ("bytes=\(length - 1)-\(length + 90)", "206", length - 1, 1),
            ("bytes=\(length)-", "416", 0, 0),
            ("bytes=16-1", "416", 0, 0),
            ("bytes=-0", "416", 0, 0),
            ("bytes=wrong", "416", 0, 0),
            ("bytes=1-2,4-5", "200", 0, length),
            ("unknown=1-2", "200", 0, length)
        ]
        for (range, status, start, count) in ranges {
            let response = plan("GET", ["RaNgE: " + range])
            try expect(response.status.hasPrefix(status) && response.start == start && response.bodyLength == count, range)
        }
        let direct = plan("GET", ["getMediaInfo.sec: 1"])
        try expect(direct.status.hasPrefix("200") && direct.bodyLength == length &&
                   direct.fields.contains("MediaInfo.sec: SEC_Duration=12500;") &&
                   direct.fields.contains("Content-Type: video/x-matroska") &&
                   direct.fields.contains(where: { $0.contains("DLNA.ORG_OP=01;DLNA.ORG_CI=0") }), "Direct play headers")
        let head = plan("HEAD")
        try expect(head.status.hasPrefix("200") && head.bodyLength == 0 && head.fields.contains("Content-Length: \(length)"), "HEAD")
        let headProbe = plan("HEAD", ["Range: bytes=0-"])
        try expect(headProbe.status.hasPrefix("206") && headProbe.bodyLength == 0 &&
                   headProbe.fields.contains("Content-Range: bytes 0-\(length - 1)/\(length)"), "DLNA length probe")
        let headSlice = plan("HEAD", ["Range: bytes=0-1"])
        try expect(headSlice.status.hasPrefix("206") && headSlice.bodyLength == 0 &&
                   headSlice.fields.contains("Content-Length: 2"), "HEAD slice has only headers")
        try expect(plan("GET", ["TimeSeekRange.dlna.org: npt=7.0-"]).status.hasPrefix("406"),
                   "A time-only request must never restart at byte zero")
        let timeProbe = plan("HEAD", ["TimeSeekRange.dlna.org: npt=0-", "getMediaInfo.sec: 1"])
        try expect(timeProbe.status.hasPrefix("200") && timeProbe.bodyLength == 0 &&
                   timeProbe.fields.contains("Content-Length: \(length)") &&
                   timeProbe.fields.contains("TimeSeekRange.dlna.org: npt=0:00:00.000-0:00:12.500/0:00:12.500") &&
                   timeProbe.fields.contains("MediaInfo.sec: SEC_Duration=12500;"),
                   "Renderer startup HEAD npt=0- returned \(timeProbe.status)")
        let samsungRequest = ["GET \(media.path) HTTP/1.0", "getcontentFeatures.dlna.org: 1",
                              "transferMode.dlna.org: Streaming", "getMediaInfo.sec: 1",
                              "TimeSeekRange.dlna.org: npt=0-", "Host: example.local"].joined(separator: "\r\n")
        let samsungStart = HTTPMediaResponse.plan(for: media, header: samsungRequest)
        try expect(samsungStart.status.hasPrefix("200") && samsungStart.bodyLength == length &&
                   (try media.read(at: samsungStart.start, count: Int(samsungStart.bodyLength))) == expected,
                   "Samsung-style HTTP/1.0 startup returns the original media bytes")
        for zero in ["0", "0.000", "00:00:00", "0:00:00.000"] {
            let start = plan("GET", ["TimeSeekRange.dlna.org: npt=\(zero)-"])
            try expect(start.status.hasPrefix("200") && start.start == 0 && start.bodyLength == length,
                       "Initial DLNA GET \(zero) must allow the entire episode")
        }
        for time in ["0.001-", "00:00:01.000-", "0-9", "0-1/2", "-", "00:00:-"] {
            try expect(plan("GET", ["TimeSeekRange.dlna.org: npt=\(time)"]).status.hasPrefix("406"),
                       "Refuse unsupported time interval \(time) without replaying the beginning")
        }
        try expect(plan("GET", ["PlaySpeed.dlna.org: 2"]).status.hasPrefix("406"), "Unsupported trick play")
        try expect(plan("GET", ["PlaySpeed.dlna.org: 2", "Range: bytes=0-15"]).status.hasPrefix("406"), "Byte range cannot enable an unsupported speed")
        try expect(plan("GET", ["PlaySpeed.dlna.org: 1"]).status.hasPrefix("200"), "Normal playback speed")
        let mixedSeek = plan("GET", ["TimeSeekRange.dlna.org: npt=0.1-", "Range: bytes=9-10"])
        try expect(mixedSeek.status.hasPrefix("206") && mixedSeek.start == 9 && mixedSeek.bodyLength == 2,
                   "Honor byte fallback supplied by DLNA peer")
        try expect(mixedSeek.timeRequest?.includesBytes == true && mixedSeek.timeRequest?.fromBeginning == false &&
                   timeProbe.timeRequest?.fromBeginning == true && direct.timeRequest == nil,
                   "Seek diagnostics must agree with the parsed request")
        try expect(plan("GET", ["If-None-Match: W/" + media.etag]).status.hasPrefix("304"), "ETag validation")
        try expect(plan("GET", ["If-Range: \"different\"", "Range: bytes=-3"]).bodyLength == length, "Stale If-Range")
        try expect(plan("GET", ["If-Range: " + media.etag, "Range: bytes=-3"]).bodyLength == 3, "Matching If-Range")
        try expect(plan("POST").status.hasPrefix("405"), "Methods")
        try expect(plan("GET", [], path: "/media/not-issued/video.mkv").status.hasPrefix("404"), "Ungrantable paths")
        try expect(plan("GET", [], path: "?" + media.path).status.hasPrefix("404"), "A query alone is not a media path")
        try expect(plan("GET", [], path: media.path + "?v=1").status.hasPrefix("200"), "Ignore query after a valid path")
        let replacement = try PublishedMovie(file: file, mimeType: "video/x-matroska", duration: nil, id: UUID())
        let oldToken = HTTPMediaResponse.plan(for: replacement, header: "GET \(media.path) HTTP/1.1")
        try expect(oldToken.status.hasPrefix("404"), "Previous token rejected by new publication")
        var streamed = Data()
        while streamed.count < expected.count {
            let bytes = try media.read(at: Int64(streamed.count), count: min(256 * 1024, expected.count - streamed.count))
            streamed.append(bytes)
        }
        try expect(streamed == expected, "Entire file delivered byte-for-byte across read boundaries")
        let sliced = try media.read(at: 256 * 1024 - 4, count: 17)
        try expect(sliced == expected[(256 * 1024 - 4)..<(256 * 1024 + 13)], "Independent positional reads")
        let emptyFile = directory.appendingPathComponent("empty")
        try Data().write(to: emptyFile)
        let empty = try PublishedMovie(file: emptyFile, mimeType: "video/mp4", duration: nil, id: UUID())
        let unsatisfiable = HTTPMediaResponse.plan(for: empty, header: "GET \(empty.path) HTTP/1.1\r\nRange: bytes=0-")
        try expect(unsatisfiable.fields.contains("Content-Range: bytes */0"), "Range over empty file")
        print("PASS 14 byte ranges, HEAD/GET/conditional headers, DLNA duration probes, start-at-zero playback and unsupported time-only seeks, token isolation, complete bytes, concurrent-safe offsets and empty files")

        let pipe = directory.appendingPathComponent("replacement.mkv")
        guard mkfifo(pipe.path, 0o600) == 0 else { throw CheckFailure("Could not create fixture FIFO") }
        do {
            _ = try PublishedMovie(file: pipe, mimeType: "video/mp4", duration: nil, id: UUID())
            throw CheckFailure("Unexpectedly published a non-regular file")
        } catch is FileServerError { /* Opening a replaced episode must not wait for a writer. */ }

        let missing = directory.appendingPathComponent("missing-private-filename.mp4")
        do {
            _ = try PublishedMovie(file: missing, mimeType: "video/mp4", duration: nil, id: UUID())
            throw CheckFailure("Unexpectedly published a missing file")
        } catch let error as FileServerError {
            try expect((error.underlyingError as NSError?)?.code == Int(ENOENT) &&
                       error.localizedDescription.contains("Файл не найден") &&
                       !error.localizedDescription.contains(missing.lastPathComponent),
                       "Missing file retains the filesystem error and presents a helpful message")
        }

        let unpublished = FileServer()
        let staleURL = URL(string: "http://127.0.0.1:8000" + media.path)!
        try expect(try await !unpublished.isReachable(at: staleURL, from: "127.0.0.1"), "Recovery cannot reuse an inactive listener")

        if let problem = try restrictedLoopback() {
            if CommandLine.arguments.contains("--require-network") { throw CheckFailure(problem) }
            print("SKIP live TCP checks: \(problem)")
            return
        }
        try await checkLive(file: file, expected: expected)
    }

    private static func checkSharedTimeSeek() async throws {
        let cache = TransportSliceCache()
        let range = MediaTimeRange("npt=10-", duration: 30)!
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let compute: @Sendable () async throws -> TransportSlice? = {
            calls.withLock { $0 += 1 }
            try await Task.sleep(for: .milliseconds(80))
            return TransportSlice(bytes: 188..<376, start: 10, end: 30)
        }
        async let head = cache.resolve(revision: "initial", range: range, compute: compute)
        async let get = cache.resolve(revision: "initial", range: range, compute: compute)
        let (probe, body) = try await (head, get)
        try expect(probe?.bytes == 188..<376 && body?.bytes == probe?.bytes && calls.withLock { $0 } == 1,
                   "Overlapping HEAD and GET share one time-seek analysis")
        _ = try await cache.resolve(revision: "initial", range: range, compute: compute)
        _ = try await cache.resolve(revision: "changed", range: range, compute: compute)
        try expect(calls.withLock { $0 } == 2, "Reuse only the same range of the same file revision")
        print("PASS overlapping timed HEAD/GET share one index calculation, file revision invalidates the result")
    }

    /// Skip only explicit sandbox denials. Other routing, bind, or server errors must fail the test.
    static func restrictedLoopback() throws -> String? {
        func check(_ result: Int32, operation: String) throws -> String? {
            if result >= 0 { return nil }
            let code = errno
            let message = "\(operation) on 127.0.0.1: \(String(cString: strerror(code)))"
            if code == EPERM || code == EACCES { return message }
            throw CheckFailure(message)
        }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        for kind in [SOCK_STREAM, SOCK_DGRAM] {
            let fd = socket(AF_INET, kind, 0)
            if let denied = try check(fd, operation: "socket") { return denied }
            defer { close(fd) }
            addr.sin_port = kind == SOCK_STREAM ? 0 : UInt16(9).bigEndian
            let result = withUnsafePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    kind == SOCK_STREAM ? Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                                        : Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if let denied = try check(result, operation: kind == SOCK_STREAM ? "bind" : "UDP route") { return denied }
        }
        return nil
    }

    static func checkLive(file: URL, expected: Data) async throws {
        let clock = OSAllocatedUnfairLock(initialState: DispatchTime(uptimeNanoseconds: 1_000_000_000))
        let server = FileServer(transferClock: { clock.withLock { $0 } })
        defer { server.stop() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 8
        configuration.httpMaximumConnectionsPerHost = 8
        let client = URLSession(configuration: configuration)
        defer { client.invalidateAndCancel() }
        func request(_ url: URL, _ method: String = "GET", _ range: String? = nil,
                     timeRange: String? = nil) async throws -> (Data, HTTPURLResponse) {
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.setValue(range, forHTTPHeaderField: "Range")
            req.setValue(timeRange, forHTTPHeaderField: "TimeSeekRange.dlna.org")
            let (data, result) = try await client.data(for: req)
            guard let response = result as? HTTPURLResponse else { throw CheckFailure("Missing HTTP response") }
            return (data, response)
        }
        func assertRevoked(_ url: URL) async throws {
            do {
                let result = try await request(url)
                try expect(result.1.statusCode == 404, "Retired token or endpoint still serves bytes")
            } catch is URLError { /* Retiring a publication may also close its listening endpoint. */ }
        }
        let original = try await server.publish(file: file, mimeType: "video/x-matroska", rendererHost: "127.0.0.1", duration: 12.5)
        try expect(try await server.isReachable(at: original, from: "127.0.0.1"), "Published endpoint is on the current route")
        _ = try await request(original, "HEAD")
        try await checkFragmentedHeader(on: original)
        try expect(!server.hasRecentMediaTransfer(at: original, within: 60), "HEAD alone must not mark active media delivery")
        try checkRangeRetries(on: original, expected: expected)
        try expect(server.hasRecentMediaTransfer(at: original, within: 60), "Body data has been sent for this publication")
        let sent = clock.withLock { $0 }
        for offset in [-125, 0, 125] {
            clock.withLock { $0 = sent + .nanoseconds(20_000_000_000 + offset) }
            try expect(clock.withLock { $0.uptimeNanoseconds - sent.uptimeNanoseconds } == UInt64(20_000_000_000 + offset), "Test clock precision")
            try expect(server.hasRecentMediaTransfer(at: original, within: 20) == (offset <= 0),
                       "Completed body freshness at 20s plus \(offset)ns")
        }
        let full = try await request(original)
        try expect(full.1.statusCode == 200 && full.0 == expected, "Full HTTP GET compared with original")
        let range = try await request(original, "GET", "bytes=40-549")
        try expect(range.1.statusCode == 206 && range.0 == expected[40...549] &&
                   range.1.value(forHTTPHeaderField: "Content-Range") == "bytes 40-549/\(expected.count)", "HTTP partial GET")
        let bad = try await request(original, "GET", "bytes=99999999-")
        try expect(bad.1.statusCode == 416 && bad.0.isEmpty, "HTTP 416")
        let head = try await request(original, "HEAD")
        try expect(head.1.statusCode == 200 && head.0.isEmpty &&
                   head.1.expectedContentLength == Int64(expected.count), "HTTP HEAD")
        let probe = try await request(original, "HEAD", "bytes=0-")
        try expect(probe.1.statusCode == 206 && probe.0.isEmpty &&
                   probe.1.value(forHTTPHeaderField: "Content-Range") == "bytes 0-\(expected.count - 1)/\(expected.count)",
                   "HTTP DLNA length probe")
        let timeProbe = try await request(original, "HEAD", timeRange: "npt=0-")
        try expect(timeProbe.1.statusCode == 200 && timeProbe.0.isEmpty &&
                   timeProbe.1.value(forHTTPHeaderField: "TimeSeekRange.dlna.org") == "npt=0:00:00.000-0:00:12.500/0:00:12.500",
                   "HTTP renderer duration probe")
        let startup = try await request(original, timeRange: "npt=00:00:00.000-")
        try expect(startup.1.statusCode == 200 && startup.0 == expected, "HTTP renderer initial media GET")
        let timeOnly = try await request(original, timeRange: "npt=7.0-")
        try expect(timeOnly.1.statusCode == 406 && timeOnly.0.isEmpty, "HTTP DLNA time-only refusal")
        try await checkConcurrentRanges(on: original, expected: expected, client: client)
        let transportSamples = ProcessInfo.processInfo.environment["LUMACAST_TEST_TS_DIR"].map { path in
            ["vbr.ts", "cbr.ts", "disc.m2ts"].map { URL(fileURLWithPath: path).appendingPathComponent($0) }
        } ?? []
        for ts in transportSamples {
            let data = try Data(contentsOf: ts)
            let resource = try PublishedMovie(file: ts, mimeType: "video/mp2t", duration: 30, id: UUID())
            let timeHeader = "HEAD \(resource.path) HTTP/1.1\r\nTimeSeekRange.dlna.org: npt=7-9"
            let layout: TransportPacketLayout = ts.pathExtension == "m2ts" ? .m2ts : .ts
            try expect(resource.transportLayout == layout && HTTPMediaResponse.plan(for: resource, header: timeHeader).requestedTime != nil,
                       "Advertise time seek for a program containing video")
            let packet = Int64(layout.rawValue)
            for wrong in [TransportSlice(bytes: 0..<packet, start: 8, end: 9),
                          TransportSlice(bytes: 0..<packet, start: 7, end: 6),
                          TransportSlice(bytes: 1..<(packet + 1), start: 7, end: 9),
                          TransportSlice(bytes: 0..<(resource.length + packet), start: 7, end: 9)] {
                try expect(HTTPMediaResponse.plan(for: resource, header: timeHeader, timed: wrong).status.hasPrefix("406"),
                           "Never advertise mismatched time and byte boundaries")
            }
            for invalid in ["npt=00:0:07-", "npt=.2-", "npt=7-3", "npt=0:60:00-", "npt=00:00:60-"] {
                try expect(MediaTimeRange(invalid, duration: 30) == nil, "Reject invalid clock interval \(invalid)")
            }
            let noProgram = ts.deletingLastPathComponent().appendingPathComponent("no-program.ts")
            var emptyPackets = Data(repeating: 0, count: layout.rawValue * 7)
            for sync in stride(from: layout.syncOffset, to: emptyPackets.count, by: layout.rawValue) { emptyPackets[sync] = 0x47 }
            try emptyPackets.write(to: noProgram)
            let empty = try PublishedMovie(file: noProgram, mimeType: "video/mp2t", duration: 30, id: UUID())
            try expect(!empty.supportsTimeSeek, "Packet spacing alone cannot advertise timed seeks")
            let onlyTables = ts.deletingLastPathComponent().appendingPathComponent("tables.ts")
            var headers = Data()
            for offset in stride(from: 0, to: min(data.count, layout.rawValue * 512), by: layout.rawValue) {
                let sync = offset + layout.syncOffset
                let pid = Int(data[sync + 1] & 31) * 256 + Int(data[sync + 2])
                if pid == 0 || pid == (layout == .m2ts ? 256 : 4096) { headers.append(data[offset..<(offset + layout.rawValue)]) }
            }
            try headers.write(to: onlyTables)
            let silent = try PublishedMovie(file: onlyTables, mimeType: "video/mp2t", duration: 30, id: UUID())
            try expect(headers.count >= layout.rawValue * 3 && !silent.supportsTimeSeek, "Program tables without matching video cannot advertise a timed seek")
            let timed = try await server.publish(file: ts, mimeType: "video/mp2t", rendererHost: "127.0.0.1", duration: 30)
            let head = try await request(timed, "HEAD", timeRange: "npt=7.2-")
            let tail = try await request(timed, timeRange: "npt=7.2-")
            let duration = tail.1.value(forHTTPHeaderField: "TimeSeekRange.dlna.org") ?? ""
            try expect(head.0.isEmpty && head.1.statusCode == 206 && head.1.expectedContentLength == Int64(tail.0.count)
                       && head.1.value(forHTTPHeaderField: "Content-Range") == tail.1.value(forHTTPHeaderField: "Content-Range"), "Timed HEAD matches GET")
            try expect(tail.1.statusCode == 206 && duration == "npt=7.000-30.000/30.000" &&
                       !tail.0.isEmpty && tail.0.count < data.count && data.suffix(tail.0.count) == tail.0,
                       "TS seek must return the preceding keyframe with original bytes: \(tail.1.statusCode) \(duration)")
            let bounded = try await request(timed, timeRange: "npt=00:00:07.2-00:00:08.7")
            try expect(bounded.1.statusCode == 206 && bounded.1.value(forHTTPHeaderField: "TimeSeekRange.dlna.org") == "npt=7.000-9.000/30.000"
                       && !bounded.0.isEmpty && bounded.0 == tail.0.prefix(bounded.0.count), "Bounded TS seek returns aligned GOPs")
            let late = try await request(timed, "HEAD", timeRange: "npt=23.2-24.9")
            try expect(late.1.statusCode == 206 && late.1.value(forHTTPHeaderField: "TimeSeekRange.dlna.org") == "npt=23.000-25.000/30.000",
                       "Keyframe lookup in the middle of a transport uses the resource timeline")
            try expect(try await request(timed, timeRange: "npt=123-").1.statusCode == 406, "Outside TS duration")
            let clip = ts.deletingLastPathComponent().appendingPathComponent("response.ts")
            try bounded.0.write(to: clip)
            let ffmpeg = try MediaTools.executable("ffmpeg")
            _ = try await ToolCommand.run(ffmpeg, ["-v", "error", "-xerror", "-i", clip.path, "-map", "0:v:0", "-f", "null", "-"], timeout: 10)
            let ffprobe = try MediaTools.executable("ffprobe")
            let packetData = try await ToolCommand.run(ffprobe, ["-v", "error", "-select_streams", "v:0", "-show_packets", "-show_entries", "packet=pts_time,flags", "-of", "json", clip.path], timeout: 10)
            let packets = try MediaTools.json(packetData)["packets"] as? [MediaTools.Fields] ?? []
            let start = (packets.first?["pts_time"] as? String).flatMap(Double.init) ?? 0
            let origin = try await MediaTools.probe(ts).timelineStart
            try expect(packets.count == 50 && (packets.first?["flags"] as? String)?.contains("K") == true
                       && abs(start - origin - 7) < 0.001, "Decodable two-second range starts at its reported keyframe")
            let stale = try await server.publish(file: ts, mimeType: "video/mp2t", rendererHost: "127.0.0.1", duration: 48)
            try expect(try await request(stale, "HEAD", timeRange: "npt=7.2-").1.statusCode == 406,
                       "A stale duration must never be echoed as a verified playback interval")
            print("PASS DLNA timed seeks for \(ts.lastPathComponent) over TCP, aligned ranges and independently decodable video")
        }
        let sparseSamples = ProcessInfo.processInfo.environment["LUMACAST_TEST_TS_DIR"].map { path in
            ["long-gop.ts", "long-gop.m2ts"].map { URL(fileURLWithPath: path).appendingPathComponent($0) }
        } ?? []
        for longGOP in sparseSamples {
            let url = try await server.publish(file: longGOP, mimeType: "video/mp2t", rendererHost: "127.0.0.1", duration: 57)
            for (requested, expected) in [("15.25-25", "0.000-40.000"), ("33.25-", "20.000-57.000")] {
                let (body, response) = try await request(url, timeRange: "npt=" + requested)
                try expect(response.statusCode == 206 && response.value(forHTTPHeaderField: "TimeSeekRange.dlna.org") == "npt=" + expected + "/57.000",
                           "Resolve both boundaries of a 20-second GOP: " + requested)
                let clip = longGOP.deletingLastPathComponent().appendingPathComponent("long-slice.ts")
                try body.write(to: clip)
                let ffmpeg = try MediaTools.executable("ffmpeg")
                _ = try await ToolCommand.run(ffmpeg, ["-v", "error", "-xerror", "-i", clip.path, "-map", "0:v:0", "-f", "null", "-"], timeout: 10)
            }
            print("PASS sparse keyframes in \(longGOP.lastPathComponent) over TCP with independently decodable timed ranges")
        }
        let next = try await server.publish(file: file, mimeType: "video/x-matroska", rendererHost: "127.0.0.1")
        try expect(original.path != next.path, "Token rotation")
        try expect(!server.hasRecentMediaTransfer(at: original, within: 60) && !server.hasRecentMediaTransfer(at: next, within: 60),
                   "Replacing the film resets transfer evidence")
        try expect(try await !server.isReachable(at: original, from: "127.0.0.1"), "Recovery rejects a retired token")
        try await assertRevoked(original)
        let tail = try await request(next, "GET", "bytes=-17")
        try expect(tail.0 == expected.suffix(17), "Replay from a new URL")
        server.revoke()
        try expect(!server.hasRecentMediaTransfer(at: next, within: 60), "Revocation clears transfer evidence")
        try await assertRevoked(next)
        // Leave a large GET open with a tiny receive window, issue a seek on a
        // different socket and abandon the original request halfway through.
        let largeFile = file.deletingLastPathComponent().appendingPathComponent("large.mkv")
        try expected.write(to: largeFile)
        let writer = try FileHandle(forWritingTo: largeFile)
        let size: UInt64 = 48 * 1024 * 1024
        try writer.seek(toOffset: size - 17)
        try writer.write(contentsOf: expected.suffix(17))
        try writer.close()
        let large = try await server.publish(file: largeFile, mimeType: "video/x-matroska", rendererHost: "127.0.0.1")
        do {
            let slow = try connect(to: large)
            defer { close(slow) }
            var smallWindow: Int32 = 4096
            setsockopt(slow, SOL_SOCKET, SO_RCVBUF, &smallWindow, socklen_t(MemoryLayout<Int32>.size))
            try send("GET \(large.path) HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=0-\r\n\r\n", to: slow)
            var firstByte: UInt8 = 0
            try expect(recv(slow, &firstByte, 1, 0) == 1, "Slow reader began receiving the long response")
            let seek = try await request(large, "GET", "bytes=-17")
            try expect(seek.1.statusCode == 206 && seek.0 == expected.suffix(17), "New range can pass a stalled reader")
        }
        let retry = try await request(large, "GET", "bytes=17-20")
        try expect(retry.0 == expected[17...20], "Abandoning a GET must preserve independent retry offsets")
        print("PASS live localhost HEAD/GET/206/406/416, keep-alive, pipelined retries, stalled readers, byte identity and revocation")
    }

    static func checkConcurrentRanges(on url: URL, expected: Data, client: URLSession) async throws {
        let size = 64 * 1024
        try await withThrowingTaskGroup(of: Void.self) { group in
            for reader in 0..<8 {
                group.addTask {
                    for sequence in 0..<150 {
                        let start = (reader * 65537 + sequence * 7919) % (expected.count - size + 1)
                        let end = start + size
                        var request = URLRequest(url: url)
                        request.setValue("bytes=\(start)-\(end - 1)", forHTTPHeaderField: "Range")
                        let (data, response) = try await client.data(for: request)
                        try expect((response as? HTTPURLResponse)?.statusCode == 206 && data == expected[start..<end],
                                   "Incorrect concurrent range for reader \(reader), request \(sequence)")
                    }
                }
            }
            try await group.waitForAll()
        }
        print("PASS 8 concurrent readers, 1,200 overlapping ranges and 75 MiB verified byte for byte")
    }

    static func checkFragmentedHeader(on url: URL) async throws {
        let prefix = "HEAD \(url.path) HTTP/1.1\r\nConnection: close\r\nX-Pad: "
        for extra in 0...1 {
            let fd = try connect(to: url)
            defer { close(fd) }
            let padding = String(repeating: "a", count: 16 * 1024 + extra - prefix.utf8.count)
            // Both requests must still be incomplete and below the rejection
            // threshold until the last write, even on a fast loopback socket.
            try send(prefix + padding + "\r\n", to: fd)
            try await Task.sleep(for: .milliseconds(50))
            try send("\r\n", to: fd)
            var response = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while response.count < 12 {
                let count = Darwin.recv(fd, &buffer, buffer.count, 0)
                if count < 0 && errno == EINTR { continue }
                try expect(count > 0, "Missing response to fragmented header")
                response.append(contentsOf: buffer.prefix(count))
            }
            let expected = extra == 0 ? "200" : "431"
            try expect(String(decoding: response, as: UTF8.self).hasPrefix("HTTP/1.1 " + expected),
                       "Header limit depends on TCP segmentation")
        }
        print("PASS fragmented header delimiter at the 16 KiB boundary and oversized request")
    }

    /// Use one real TCP stream so a client library cannot silently reconnect
    /// between HEAD, repeated ranges, and a range that spans two disk reads.
    static func checkRangeRetries(on url: URL, expected: Data) throws {
        let fd = try connect(to: url)
        defer { close(fd) }
        let requests: [(String, String?, String, Data)] = [
            ("HEAD", nil, "200", Data()),
            ("GET", "bytes=0-1", "206", expected.prefix(2)),
            ("GET", "bytes=0-1", "206", expected.prefix(2)),
            ("GET", "bytes=262140-524291", "206", expected.subdata(in: 262140..<524292)),
            ("GET", "bytes=99999999-", "416", Data())
        ]
        let wire = requests.map { method, range, _, _ in
            var lines = ["\(method) \(url.path) HTTP/1.1", "Host: 127.0.0.1"]
            if let range { lines.append("Range: " + range) }
            return (lines + ["", ""]).joined(separator: "\r\n")
        }.joined()
        try send(wire, to: fd)
        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 32768)
        while true {
            let count = Darwin.recv(fd, &buffer, buffer.count, 0)
            if count < 0 && errno == EINTR { continue }
            try expect(count >= 0, "Read pipelined ranges before timeout")
            if count == 0 { break }
            reply.append(contentsOf: buffer.prefix(count))
        }
        var cursor = reply.startIndex
        for (_, _, status, body) in requests {
            guard let end = reply[cursor...].range(of: Data([13, 10, 13, 10])) else { throw CheckFailure("Missing HTTP response") }
            let headers = String(decoding: reply[cursor..<end.lowerBound], as: UTF8.self)
            let persistence = status == "416" ? "close" : "keep-alive"
            try expect(headers.hasPrefix("HTTP/1.1 " + status) && headers.contains("Connection: " + persistence),
                       "Repeated range status and connection lifecycle")
            cursor = end.upperBound
            try expect(reply[cursor...].starts(with: body), "Repeated range bytes or HEAD framing differ")
            cursor += body.count
        }
        try expect(cursor == reply.endIndex, "Exactly one complete response per pipelined request")
    }

    static func connect(to url: URL) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw CheckFailure("TCP socket: \(errno)") }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var flag: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(url.port!).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &addr) { address in
            address.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { close(fd); throw CheckFailure("TCP connection for HTTP requests") }
        return fd
    }

    static func send(_ request: String, to fd: Int32) throws {
        try Data(request.utf8).withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let sent = Darwin.send(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                if sent < 0 && errno == EINTR { continue }
                guard sent > 0 else { throw CheckFailure("Send HTTP request") }
                offset += sent
            }
        }
    }
}
