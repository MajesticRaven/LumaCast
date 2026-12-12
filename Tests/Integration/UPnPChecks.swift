import Foundation
import os

private enum CheckFailure: Error, CustomStringConvertible {
    case failed(String)
    var description: String {
        switch self { case .failed(let detail): return detail }
    }
}

private func require(_ value: Bool, _ detail: String) throws {
    if !value { throw CheckFailure.failed(detail) }
}

private final class ReceiverFixture: URLProtocol, @unchecked Sendable {
    static let descriptorURL = URL(string: "http://127.0.0.1:1901/descriptions/av.xml")!
    static let mediaURL = URL(string: "http://127.0.0.1:9010/movie?id=1&v=2")!
    static let avService = "urn:schemas-upnp-org:service:AVTransport:1"
    static let descriptor = """
    <?xml version="1.0"?>
    <root xmlns="urn:schemas-upnp-org:device-1-0"><device><deviceType>urn:schemas-upnp-org:device:Basic:1</deviceType><deviceList><device>
      <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType><UDN>uuid:Samsung-FIXTURE</UDN>
      <friendlyName>55″ OLED &amp; TV</friendlyName><modelName>QE55S92CATXXH</modelName><serviceList>
      <service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><controlURL>../ctl/avtransport</controlURL></service>
      <service><serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType><controlURL>/ctl/connection</controlURL></service>
      </serviceList></device></deviceList></device></root>
    """
    // Each fixture mutation is sequenced around the preceding awaited URLSession request.
    static var originalDescriptor: (URL, Data)?
    static var overrideDescriptor: String?
    static var descriptorFailure: URLError.Code?
    static var failPosition = false
    static var transportState = "PLAYING"
    static var transportStatus = "OK"
    static var seekResponses: [Int] = []
    static var reportedTime = "00:04:20.5"
    static var absoluteClockOnly = false
    static var ignoreSeek = false
    static var reportedTimes: [String] = []
    enum URIReport { case missing, foreign }
    static var uriAfterNextSeek: URIReport?
    static var nextURIReport: URIReport?
    static var rejectFirstMetadata = false
    static var actions: [(String, String)] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        if request.httpMethod == "GET" {
            if let code = Self.descriptorFailure {
                client?.urlProtocol(self, didFailWithError: URLError(code))
                return
            }
            if let (cached, data) = Self.originalDescriptor, url == cached {
                respond(data)
            } else if url == Self.descriptorURL {
                respond(Data((Self.overrideDescriptor ?? Self.descriptor).utf8))
            } else {
                respond(Data(), status: 404)
            }
            return
        }
        let header = (request.value(forHTTPHeaderField: "SOAPACTION") ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        let name = header.split(separator: "#").last.map(String.init) ?? ""
        let body = String(decoding: requestData(), as: UTF8.self)
        Self.actions.append((name, body))
        var content: String
        var code = 0
        switch name {
        case "GetProtocolInfo": content = "<Sink>http-get:*:video/mp4:*</Sink>"
        case "GetTransportInfo":
            content = "<CurrentTransportState>\(Self.transportState)</CurrentTransportState><CurrentTransportStatus>\(Self.transportStatus)</CurrentTransportStatus>"
        case "GetPositionInfo":
            if !Self.reportedTimes.isEmpty { Self.reportedTime = Self.reportedTimes.removeFirst() }
            let relative = Self.absoluteClockOnly ? "NOT_IMPLEMENTED" : Self.reportedTime
            let absolute = Self.absoluteClockOnly ? Self.reportedTime : "00:10:00"
            var uri = "http://127.0.0.1:9010/movie?id=1&amp;v=2"
            switch Self.nextURIReport {
            case .missing: uri = ""
            case .foreign:
                uri = "http://127.0.0.1:9010/other"
                Self.nextURIReport = nil
            case nil: break
            }
            content = "<TrackURI>\(uri)</TrackURI><RelTime>\(relative)</RelTime><AbsTime>\(absolute)</AbsTime><TrackDuration>01:04:30</TrackDuration>"
            if Self.failPosition { code = 401 }
        case "GetMediaInfo":
            content = "<CurrentURI>http://127.0.0.1:9010/movie?id=1&amp;v=2</CurrentURI><MediaDuration>01:04:30</MediaDuration>"
            if Self.nextURIReport == .missing {
                Self.nextURIReport = nil
                content = "<CurrentURI></CurrentURI><MediaDuration>01:04:30</MediaDuration>"
            }
        case "SetAVTransportURI":
            content = ""
            if Self.rejectFirstMetadata { code = 714; Self.rejectFirstMetadata = false }
        case "Seek":
            content = ""
            code = Self.seekResponses.isEmpty ? 0 : Self.seekResponses.removeFirst()
            if code == 0, !Self.ignoreSeek,
               let start = body.range(of: "<Target>"), let end = body.range(of: "</Target>") {
                Self.reportedTime = String(body[start.upperBound..<end.lowerBound])
                Self.nextURIReport = Self.uriAfterNextSeek
                Self.uriAfterNextSeek = nil
            }
        case "Stop": content = ""; code = 701
        default: content = ""
        }
        let result = code == 0 ? "<u:\(name)Response xmlns:u=\"\(Self.avService)\">\(content)</u:\(name)Response>"
                               : "<s:Fault><detail><UPnPError><errorCode>\(code)</errorCode><errorDescription>Fixture error</errorDescription></UPnPError></detail></s:Fault>"
        let xml = "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body>\(result)</s:Body></s:Envelope>"
        respond(Data(xml.utf8), status: code == 0 ? 200 : 500)
    }

    private func respond(_ body: Data, status: Int = 200) {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                            headerFields: ["Content-Type": "text/xml", "Content-Length": String(body.count)]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func requestData() -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 2048)
        while true {
            let size = stream.read(&buffer, maxLength: buffer.count)
            if size <= 0 { break }
            data.append(buffer, count: size)
        }
        return data
    }
}

@main struct UPnPChecks {
    static func main() async {
        UserDefaults.standard.register(defaults: [InterfaceLanguage.preferenceKey: InterfaceLanguage.russian.rawValue])
        do {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ReceiverFixture.self]
            UPnP.session = URLSession(configuration: config)
            try await run()
            print("UPnP checks passed.")
        } catch {
            fputs("UPnP checks failed: \(error)\n", stderr)
            exit(1)
        }
    }

    private static func checkNameResolution(_ expected: SSDPLocation) async throws {
        let testURL = expected.url
        let queue = DispatchQueue(label: "ssdp-fixture")
        let found = OSAllocatedUnfairLock(initialState: [SSDPLocation]())
        let verifier = SSDPLocationVerifier(queue: queue) { location in found.withLock { $0.append(location) } }
        let named = URL(string: "http://localhost:1901/descriptions/av.xml")!
        queue.sync {
            verifier.consider(named, from: "127.0.0.2")
            verifier.consider(testURL, from: "127.0.0.2")
            verifier.consider(named, from: "127.0.0.1")
        }
        let limit = ContinuousClock.now + .seconds(2)
        while found.withLock({ $0.isEmpty }), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
        queue.sync { verifier.stop() }
        let verified = found.withLock { $0 }
        try require(verified == [expected], "Match resolved names to the sender")
    }

    private static func run() async throws {
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await UPnP.discover()
        }
        do {
            _ = try await cancelled.value
            throw CheckFailure.failed("Cancelled discovery continued")
        } catch is CancellationError { }

        // Resolve only local names and pin the descriptor and its advertised
        // absolute service URLs to the IPv4 address that sent the discovery reply.
        let testURL = ReceiverFixture.descriptorURL
        let pinned = SSDPLocation(url: testURL, advertisedHost: "localhost")
        if CommandLine.arguments.contains("--without-mdns") {
            print("SKIP system mDNS resolution (disabled for this run)")
        } else {
            try await checkNameResolution(pinned)
        }
        let endpoint = try pinned.endpoint(URL(string: "http://localhost:2900/control?instance=1")!)
        try require(endpoint.absoluteString == "http://127.0.0.1:2900/control?instance=1", "Pin absolute service URLs too")
        try require((try? pinned.endpoint(URL(string: "http://other.local/control")!)) == nil,
                    "Reject unverified endpoint names")
        try await checkManualHostAliases(testURL)
        ReceiverFixture.overrideDescriptor = ReceiverFixture.descriptor.replacingOccurrences(of: "../ctl/avtransport",
                                                                                             with: "http://localhost:1901/ctl/avtransport")
        let namedReceiver = try await UPnP.device(at: pinned)
        let saved = try JSONDecoder().decode(RendererDevice.self, from: JSONEncoder().encode(namedReceiver))
        let refreshed = try await UPnP.device(at: saved.location)
        try require(refreshed.controlURL.host == "127.0.0.1" && refreshed.controlURL.path == "/ctl/avtransport" && refreshed.location == pinned,
                    "Reconnect a verified numeric address whose service uses the advertised hostname")
        ReceiverFixture.overrideDescriptor = nil
        let incoming = AsyncThrowingStream<SSDPLocation, Error>.makeStream()
        let firstID = OSAllocatedUnfairLock<String?>(initialState: nil)
        let resolving = Task { try await UPnP.resolve(incoming.stream) { device in firstID.withLock { $0 = device.id } } }
        incoming.continuation.yield(SSDPLocation(url: testURL))
        let deadline = ContinuousClock.now + .seconds(3)
        while firstID.withLock({ $0 == nil }), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let earlyID = firstID.withLock { $0 }
        incoming.continuation.finish(throwing: URLError(.networkConnectionLost))
        let resolved = try await resolving.value
        try require(earlyID == "uuid:samsung-fixture" && resolved.map(\.id) == [earlyID], "Publish verified TV immediately and retain it if multicast ends with an error")
        let receiver = try await UPnP.device(at: testURL)
        try require(receiver.id == "uuid:samsung-fixture" && receiver.name == "55″ OLED & TV", "Embedded renderer identity")
        try require(receiver.controlURL.path == "/ctl/avtransport" && receiver.connectionURL?.path == "/ctl/connection", "Relative service URLs")
        try require(receiver.isSamsungTV, "S92C model without a manufacturer is recognized")
        let genericDescriptor = ReceiverFixture.descriptor.replacingOccurrences(of: "QE55S92CATXXH", with: "Smart TV")
        ReceiverFixture.overrideDescriptor = genericDescriptor.replacingOccurrences(of: "<modelName>",
            with: "<manufacturer>Samsung Electronics Co., Ltd.</manufacturer><modelName>")
        let genericSamsung = try await UPnP.device(at: testURL)
        try require(genericSamsung.isSamsungTV && genericSamsung.manufacturer == "Samsung Electronics Co., Ltd.",
                    "Generic renderer identifies its manufacturer without a product number")
        var legacy = try JSONDecoder().decode(RendererDevice.self, from: JSONEncoder().encode(receiver))
        legacy.model = "Samsung TV DMR"
        try require(legacy.manufacturer == nil && legacy.isSamsungTV, "Legacy generic Samsung model")
        legacy.model = "Smart TV"
        legacy.name = "[TV] Samsung OLED"
        try require(legacy.isSamsungTV, "Legacy renderer with branded friendly name")
        legacy.manufacturer = "Other display vendor"
        try require(!legacy.isSamsungTV, "User-chosen name must not override another manufacturer")
        legacy.manufacturer = nil
        legacy.name = "Living Room TV"
        try require(!legacy.isSamsungTV, "Generic unbranded renderer keeps its normal playback path")
        ReceiverFixture.overrideDescriptor = nil

        let sink = try await UPnP.protocols(receiver)
        try require(sink == "http-get:*:video/mp4:*", "Input protocols")
        let state = try await UPnP.status(receiver)
        try require(state.state == "PLAYING" && state.position == 260.5 && state.duration == 3870 && state.uri == ReceiverFixture.mediaURL, "Playback status")
        ReceiverFixture.absoluteClockOnly = true
        let absolute = try await UPnP.status(receiver)
        try require(absolute.position == 260.5 && absolute.uri == ReceiverFixture.mediaURL,
                    "Read absolute time for an identified track when its relative clock is unavailable")
        for invalid in ["00::04:20", "00:04:20:", "1.5:00:00", "1e9:00:00", "0:0:1e1", "600000:00:00", "0:60:00"] {
            ReceiverFixture.reportedTime = invalid
            let sample = try await UPnP.status(receiver)
            try require(sample.position == nil, "Malformed receiver clock became a bookmark: \(invalid)")
        }
        ReceiverFixture.reportedTime = "1:2:3.75"
        let unpadded = try await UPnP.status(receiver)
        try require(unpadded.position == 3723.75, "Unpadded fractional clock was lost")
        let absoluteSeek = try await UPnP.seek(receiver, seconds: 70.2, expectedURI: ReceiverFixture.mediaURL)
        try require(absoluteSeek == 70, "Confirm seek using absolute time")
        ReceiverFixture.absoluteClockOnly = false
        ReceiverFixture.transportState = "NO_MEDIA_PRESENT"
        ReceiverFixture.transportStatus = "ERROR_OCCURRED"
        ReceiverFixture.actions = []
        let idle = try await UPnP.status(receiver)
        try require(idle.playbackError && idle.uri == nil && idle.position == nil && ReceiverFixture.actions.map(\.0) == ["GetTransportInfo"],
                    "Propagate receiver error and avoid querying absent media")
        ReceiverFixture.transportState = "PLAYING"
        ReceiverFixture.transportStatus = "OK"
        ReceiverFixture.failPosition = true
        let fallback = try await UPnP.status(receiver)
        try require(fallback.position == nil && fallback.duration == state.duration && fallback.uri == state.uri, "Unsupported position fallback")
        ReceiverFixture.rejectFirstMetadata = true
        try await UPnP.load(receiver, url: ReceiverFixture.mediaURL, title: "A < B & C", mime: "video/mp4", duration: 290, byteCount: 12345)
        try await UPnP.play(receiver)
        try await UPnP.pause(receiver)
        ReceiverFixture.failPosition = false
        let confirmed = try await UPnP.seek(receiver, seconds: 70.2, expectedURI: ReceiverFixture.mediaURL)
        try require(confirmed == 70, "Return the receiver's actual confirmed clock")
        let roundedSeek = try await UPnP.seek(receiver, seconds: 70.99, expectedURI: ReceiverFixture.mediaURL)
        try require(roundedSeek == 70, "A fractional bookmark already on the requested whole second is confirmed")
        let loads = ReceiverFixture.actions.filter { $0.0 == "SetAVTransportURI" }.map(\.1)
        try require(loads.count == 2 && loads[0].contains("A &amp;lt; B &amp;amp; C") && loads[0].contains("00:04:50"),
                    "DIDL metadata/title escaped for both layers")
        try require(loads[1].contains("<CurrentURIMetaData></CurrentURIMetaData>"), "Metadata rejection recovery")
        try require(ReceiverFixture.actions.contains { $0.0 == "Seek" && $0.1.contains("00:01:10") && $0.1.contains("REL_TIME") }, "Seek request")
        try require(loads[0].contains("DLNA.ORG_OP=01") && !loads[0].contains("DLNA.ORG_OP=11") && loads[0].contains("size=&quot;12345&quot;"),
                    "DIDL advertises only byte seek and actual size")
        ReceiverFixture.reportedTime = "01:30:00"
        let longSeek = try await UPnP.seek(receiver, seconds: 5_390, expectedURI: ReceiverFixture.mediaURL)
        try require(longSeek == 5_390 && ReceiverFixture.reportedTime == "01:29:50",
                    "A ten-second rewind after one hour keeps the hour in the command and receiver clock")
        func attemptedModes() -> [String] {
            ReceiverFixture.actions.filter { $0.0 == "Seek" }.map { $0.1.contains("REL_TIME") ? "REL_TIME" : "ABS_TIME" }
        }
        ReceiverFixture.actions = []
        ReceiverFixture.seekResponses = [701, 0]
        try await UPnP.seek(receiver, seconds: 91, expectedURI: ReceiverFixture.mediaURL)
        try require(attemptedModes() == ["REL_TIME", "REL_TIME"] && ReceiverFixture.reportedTime == "00:01:31", "Recover transient 701")
        try require(!ReceiverFixture.actions.contains(where: { $0.0 == "GetTransportInfo" }),
                    "A confirmed seek reads track ownership and position together")
        ReceiverFixture.actions = []
        ReceiverFixture.seekResponses = [710, 0]
        try await UPnP.seek(receiver, seconds: 40, expectedURI: ReceiverFixture.mediaURL)
        try require(attemptedModes() == ["REL_TIME", "ABS_TIME"], "Fallback from unsupported unit to single-track ABS_TIME")
        ReceiverFixture.actions = []
        ReceiverFixture.seekResponses = [701, 701, 701]
        var seekFailed = false
        do { try await UPnP.seek(receiver, seconds: 50, expectedURI: ReceiverFixture.mediaURL) }
        catch RendererError.seekUnavailable(701) { seekFailed = true }
        try require(seekFailed && attemptedModes() == ["REL_TIME", "REL_TIME", "ABS_TIME"], "Typed persistent transition failure")
        ReceiverFixture.actions = []
        var lostOwnership = false
        do { try await UPnP.seek(receiver, seconds: 90, expectedURI: URL(string:"http://127.0.0.1/other")!) }
        catch RendererError.invalid { lostOwnership = true }
        try require(lostOwnership && attemptedModes().isEmpty, "Do not seek a different film")
        ReceiverFixture.nextURIReport = .missing
        do {
            _ = try await UPnP.seek(receiver, seconds: 73, expectedURI: ReceiverFixture.mediaURL)
            throw CheckFailure.failed("Missing URI cannot establish ownership before the initial Seek")
        } catch RendererError.invalid { }
        try require(attemptedModes().isEmpty, "Verify the URI before sending a seek command")
        ReceiverFixture.uriAfterNextSeek = .missing
        let delayedURISeek = try await UPnP.seek(receiver, seconds: 73, expectedURI: ReceiverFixture.mediaURL)
        try require(delayedURISeek == 73 && attemptedModes() == ["REL_TIME"],
                    "Wait for the same URI to return after a seek without issuing it again")
        ReceiverFixture.actions = []
        ReceiverFixture.uriAfterNextSeek = .foreign
        do {
            _ = try await UPnP.seek(receiver, seconds: 74, expectedURI: ReceiverFixture.mediaURL)
            throw CheckFailure.failed("A foreign URI during seek confirmation must abort")
        } catch RendererError.invalid { }
        try require(attemptedModes() == ["REL_TIME"], "Never retry a seek that observed a different current film")
        ReceiverFixture.ignoreSeek = true
        ReceiverFixture.reportedTime = "00:29:50"
        do {
            _ = try await UPnP.seek(receiver, seconds: 5_390, expectedURI: ReceiverFixture.mediaURL)
            throw CheckFailure.failed("An hour-short response must not confirm a seek to 1:29:50")
        } catch RendererError.seekUnavailable { }
        var unconfirmed = false
        do { try await UPnP.seek(receiver, seconds: 100, expectedURI: ReceiverFixture.mediaURL) }
        catch RendererError.seekUnavailable(0) { unconfirmed = true }
        try require(unconfirmed, "A SOAP success without a position change is not a completed seek")
        ReceiverFixture.reportedTimes = ["00:01:40", "00:01:41"]
        do {
            _ = try await UPnP.seek(receiver, seconds: 98, expectedURI: ReceiverFixture.mediaURL)
            throw CheckFailure.failed("Forward playback cannot confirm a backwards seek")
        } catch RendererError.seekUnavailable { }
        do {
            try await UPnP.stop(receiver)
            throw CheckFailure.failed("Missing transport error")
        } catch let error as RendererError {
            guard case let .soap(code, detail) = error else { throw error }
            try require(code == 701 && detail == "Fixture error", "Raw SOAP details retained for playback decisions")
            try require(!error.localizedDescription.contains(detail) && !error.localizedDescription.contains("701"),
                        "User message does not expose vendor text or a protocol code")
        }
        ReceiverFixture.descriptorFailure = .timedOut
        do {
            _ = try await UPnP.device(at: testURL)
            throw CheckFailure.failed("Missing network timeout")
        } catch let error as RendererError {
            guard case let .connection(underlying) = error else { throw error }
            try require(underlying.code == .timedOut && error.localizedDescription.contains("вовремя"),
                        "URL timeout presents Russian copy and retains the network code")
        }
        ReceiverFixture.descriptorFailure = nil

        ReceiverFixture.overrideDescriptor = ReceiverFixture.descriptor.replacingOccurrences(of: "../ctl/avtransport", with: "https://external.invalid/x")
        var rejected = false
        do { _ = try await UPnP.device(at: testURL) }
        catch { rejected = true }
        try require(rejected, "Cross-host service URL must be rejected")
        ReceiverFixture.overrideDescriptor = nil

        if CommandLine.arguments.count == 3 {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
            guard let url = URL(string: CommandLine.arguments[2]) else { throw CheckFailure.failed("Invalid cached descriptor URL") }
            ReceiverFixture.originalDescriptor = (url, bytes)
            let device = try await UPnP.device(at: url)
            try require(device.model == "QE55S92CATXXH", "Actual S92C descriptor model")
            try require(device.transportService == ReceiverFixture.avService && device.connectionURL != nil, "Actual S92C transport/connection services")
            print("Actual cached Samsung S92C descriptor parsed. No network request was sent.")
        }
    }

    private static func checkManualHostAliases(_ numericURL: URL) async throws {
        let namedURL = URL(string: "http://localhost:1901/descriptions/av.xml")!
        let descriptor = ReceiverFixture.descriptor
        defer { ReceiverFixture.originalDescriptor = nil; ReceiverFixture.overrideDescriptor = nil }
        ReceiverFixture.overrideDescriptor = descriptor.replacingOccurrences(of: "../ctl/avtransport",
                                                                                with: "http://localhost:2900/ctl/avtransport")
        let numeric = try await UPnP.device(at: numericURL)
        let rediscovered = try await UPnP.device(at: numeric.location)
        try require(numeric.controlURL.absoluteString == "http://127.0.0.1:2900/ctl/avtransport" &&
                    rediscovered.controlURL == numeric.controlURL && numeric.advertisedHost == "localhost",
                    "A manual numeric descriptor pins a verified name and remembers the alias for reconnection")
        ReceiverFixture.overrideDescriptor = ReceiverFixture.overrideDescriptor?.replacingOccurrences(
            of: "<controlURL>/ctl/connection</controlURL>",
            with: "<controlURL>https://localhost:2900/ctl/connection</controlURL>")
        do {
            _ = try await UPnP.device(at: numericURL)
            throw CheckFailure.failed("A subsequent manually verified alias endpoint must keep the original scheme")
        } catch RendererError.invalid { }

        let withBase = descriptor.replacingOccurrences(of: "<device><deviceType>",
            with: "<URLBase>http://127.0.0.1:1901/descriptions/</URLBase><device><deviceType>")
        ReceiverFixture.originalDescriptor = (namedURL, Data(withBase.utf8))
        let named = try await UPnP.device(at: namedURL)
        try require(named.descriptionURL == namedURL && named.controlURL.host == "localhost" && named.connectionURL?.host == "localhost",
                    "An equivalent numeric URLBase pins relative services to the manual descriptor host")

        ReceiverFixture.originalDescriptor = nil
        ReceiverFixture.overrideDescriptor = descriptor.replacingOccurrences(of: "../ctl/avtransport",
                                                                                with: "http://127.0.0.2:1901/ctl/avtransport")
        do {
            _ = try await UPnP.device(at: numericURL)
            throw CheckFailure.failed("A different local receiver must not be accepted as an alias")
        } catch RendererError.invalid { }
        let differentAddress = try await LocalReceiverHost.areAliases("localhost", "127.0.0.2")
        try require(!differentAddress, "The local DNS answer must match the requested numeric address")
    }
}
