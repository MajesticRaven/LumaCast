import Darwin
import Foundation

enum UPnP {
    private static let rendererType = "urn:schemas-upnp-org:device:MediaRenderer:"
    private static let servicePrefix = "urn:schemas-upnp-org:service:"
    #if UPNP_CONTRACT_TEST
    static var session = LocalRequests.makeSession()
    #else
    private static let session = LocalRequests.makeSession()
    #endif

    static func discover(onDevice: (@Sendable (RendererDevice) async -> Void)? = nil) async throws -> [RendererDevice] {
        try Task.checkCancellation()
        let scanner = SSDP()
        let responses = scanner.responses()
        return try await withTaskCancellationHandler {
            try await resolve(responses, onDevice: onDevice)
        } onCancel: { scanner.cancel() }
    }

    static func resolve(_ responses: AsyncThrowingStream<SSDPLocation, Error>,
                        onDevice: (@Sendable (RendererDevice) async -> Void)?) async throws -> [RendererDevice] {
        try await withThrowingTaskGroup(of: RendererDevice?.self) { group in
            var devices: [String: RendererDevice] = [:]
            var outstanding = 0
            var networkError: Error?
            do {
                for try await location in responses {
                    try Task.checkCancellation()
                    if outstanding == 6 {
                        if let completed = try await group.next(), let result = completed { devices[result.id] = result }
                        outstanding -= 1
                    }
                    group.addTask {
                        guard !Task.isCancelled, let verified = try? await device(at: location), !Task.isCancelled else { return nil }
                        await onDevice?(verified)
                        return verified
                    }
                    outstanding += 1
                }
            } catch {
                try Task.checkCancellation()
                networkError = error
            }
            for try await result in group { if let result { devices[result.id] = result } }
            try Task.checkCancellation()
            if devices.isEmpty, let networkError { throw networkError }
            return devices.values.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        }
    }

    static func device(at descriptionURL: URL) async throws -> RendererDevice {
        try await device(at: SSDPLocation(url: descriptionURL), verifyHostAlias: true)
    }

    static func device(at location: SSDPLocation) async throws -> RendererDevice {
        try await device(at: location, verifyHostAlias: false)
    }

    private static func device(at suppliedLocation: SSDPLocation, verifyHostAlias: Bool) async throws -> RendererDevice {
        var location = suppliedLocation
        let descriptionURL = location.url
        try validate(descriptionURL)
        let request = URLRequest(url: descriptionURL)
        let root = try await responseXML(request)
        guard let doc = root.child("root"), let top = doc.child("device") else {
            throw RendererError.invalid(L10n.text("No TV description was found at this address. Check the address."))
        }
        func renderer(_ node: XMLNode) -> XMLNode? {
            if node.child("deviceType")?.value.hasPrefix(rendererType) == true { return node }
            for child in node.child("deviceList")?.children ?? [] {
                if let match = renderer(child) { return match }
            }
            return nil
        }
        guard let target = renderer(top),
              let id = target.child("UDN")?.value, !id.isEmpty else {
            throw RendererError.invalid(L10n.text("This device doesn't accept video over the local network. Select a TV."))
        }
        func pinnedEndpoint(_ url: URL) async throws -> URL {
            if verifyHostAlias,
               let origin = descriptionURL.host?.lowercased(), let alias = url.host?.lowercased(), origin != alias {
                guard url.scheme?.lowercased() == descriptionURL.scheme?.lowercased() else {
                    throw RendererError.invalid(L10n.text("The TV provided a control address that uses a different protocol."))
                }
                try validate(url)
                if location.advertisedHost == nil, try await LocalReceiverHost.areAliases(origin, alias) {
                    location.advertisedHost = alias
                }
            }
            return try location.endpoint(url)
        }
        let candidate = doc.child("URLBase").flatMap { URL(string: $0.value, relativeTo: descriptionURL)?.absoluteURL } ?? descriptionURL
        let base = try await pinnedEndpoint(candidate)
        let services = target.child("serviceList")?.children ?? []
        func endpoint(_ name: String) async throws -> (String, URL)? {
            guard let service = services.first(where: { $0.child("serviceType")?.value.hasPrefix(servicePrefix + name + ":") == true }),
                  let type = service.child("serviceType")?.value,
                  let raw = service.child("controlURL")?.value, !raw.isEmpty,
                  let url = URL(string: raw, relativeTo: base)?.absoluteURL else { return nil }
            guard type.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 58].contains($0) }) else {
                throw RendererError.invalid(L10n.text("The TV sent invalid connection details."))
            }
            return (type, try await pinnedEndpoint(url))
        }
        guard let transport = try await endpoint("AVTransport") else {
            throw RendererError.invalid(L10n.text("This device doesn't support playback control over the network."))
        }
        let connection = try await endpoint("ConnectionManager")
        return RendererDevice(id: id.lowercased(), name: target.child("friendlyName")?.value ?? descriptionURL.host ?? id,
                              model: target.child("modelName")?.value ?? "", descriptionURL: descriptionURL,
                              controlURL: transport.1, connectionURL: connection?.1, transportService: transport.0,
                              connectionService: connection?.0 ?? servicePrefix + "ConnectionManager:1",
                              manufacturer: target.child("manufacturer")?.value, advertisedHost: location.advertisedHost)
    }

    static func protocols(_ device: RendererDevice) async throws -> String {
        guard let url = device.connectionURL else { return "" }
        try validate(url, sameHostAs: device.descriptionURL)
        return try await action("GetProtocolInfo", at: url, service: device.connectionService, args: []).child("Sink")?.value ?? ""
    }

    static func status(_ device: RendererDevice) async throws -> RendererStatus {
        let transport = try await control("GetTransportInfo", device)
        guard let state = transport.child("CurrentTransportState")?.value.uppercased(), !state.isEmpty else {
            throw RendererError.invalid(L10n.text("The TV didn't report its playback state."))
        }
        let playbackError = transport.child("CurrentTransportStatus")?.value.uppercased() == "ERROR_OCCURRED"
        if state == "NO_MEDIA_PRESENT" {
            return RendererStatus(state: state, position: nil, duration: nil, uri: nil, playbackError: playbackError)
        }
        let track = try await trackInfo(device)
        return RendererStatus(state: state, position: track.position, duration: track.duration, uri: track.uri,
                              playbackError: playbackError)
    }

    private static func trackInfo(_ device: RendererDevice) async throws -> (position: Double?, duration: Double?, uri: URL?) {
        // Some renderers omit track details while idle and during buffering.
        let track: XMLNode?
        do { track = try await control("GetPositionInfo", device) }
        catch RendererError.soap { track = nil }
        var uri = mediaURL(track?.child("TrackURI")?.value)
        var duration = seconds(track?.child("TrackDuration")?.value)
        if uri == nil {
            do {
                let media = try await control("GetMediaInfo", device)
                uri = mediaURL(media.child("CurrentURI")?.value)
                if duration == nil || duration == 0 { duration = seconds(media.child("MediaDuration")?.value) }
            } catch RendererError.soap { /* State is still authoritative. */ }
        }
        // LumaCast publishes one track per URI. Callers compare that URI before
        // applying progress or confirming a seek, so both clocks share an origin.
        let position = seconds(track?.child("RelTime")?.value) ?? uri.flatMap { _ in seconds(track?.child("AbsTime")?.value) }
        return (position, duration.flatMap { $0 > 0 ? $0 : nil }, uri)
    }

    static func load(_ device: RendererDevice, url: URL, title: String, mime: String, duration: Double?, byteCount: Int64? = nil, timeSeek: Bool = false) async throws {
        try validate(url)
        let durationField = duration.flatMap { $0.isFinite && $0 > 0 ? " duration=\"\(time($0))\"" : nil } ?? ""
        let sizeField = byteCount.flatMap { $0 >= 0 ? " size=\"\($0)\"" : nil } ?? ""
        let features = "DLNA.ORG_OP=" + (timeSeek ? "11" : "01") + ";DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"
        let didl = """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/"><item id="0" parentID="-1" restricted="1"><dc:title>\(escape(title))</dc:title><upnp:class>object.item.videoItem</upnp:class><res protocolInfo="http-get:*:\(escape(mime)):\(features)"\(durationField)\(sizeField)>\(escape(url.absoluteString))</res></item></DIDL-Lite>
        """
        do {
            _ = try await control("SetAVTransportURI", device, [("CurrentURI", url.absoluteString), ("CurrentURIMetaData", didl)])
        } catch RendererError.soap(let code, _) where code == 402 || code == 714 {
            // Some renderers accept the file only after probing the URL themselves.
            try await verifyTransport(device)
            _ = try await control("SetAVTransportURI", device, [("CurrentURI", url.absoluteString), ("CurrentURIMetaData", "")])
        }
    }

    static func play(_ device: RendererDevice) async throws { _ = try await control("Play", device, [("Speed", "1")]) }
    static func pause(_ device: RendererDevice) async throws { _ = try await control("Pause", device) }
    static func stop(_ device: RendererDevice) async throws { _ = try await control("Stop", device) }
    @discardableResult
    static func seek(_ device: RendererDevice, seconds: Double, expectedURI: URL) async throws -> Double {
        guard seconds.isFinite, seconds >= 0, seconds <= Double(Int32.max) else {
            throw RendererError.invalid(L10n.text("Choose a time within the video."))
        }
        // These renderers accept whole seconds. Confirm the time actually sent.
        let requestedSecond = seconds.rounded(.down)
        let target = time(requestedSecond)
        func ownedPosition(waitingForConfirmation: Bool = false) async throws -> Double? {
            let track = try await trackInfo(device)
            guard let uri = track.uri else {
                if waitingForConfirmation { return nil }
                throw RendererError.invalid(L10n.text("The TV hasn't reported which video is open yet."))
            }
            if uri != expectedURI {
                throw RendererError.invalid(L10n.text("The video on the TV changed during the seek."))
            }
            return track.position
        }

        // Each URI we publish represents a single track, so REL_TIME and ABS_TIME
        // use the same origin. X_DLNA_SeekTime is a capability token, not a Seek unit.
        var lastRejection = 0
        for (step, unit) in ["REL_TIME", "REL_TIME", "ABS_TIME"].enumerated() {
            if step == 1 {
                guard lastRejection == 701 else { continue }
                try await Task.sleep(nanoseconds: 450_000_000)
            }
            try Task.checkCancellation()
            let previous = try await ownedPosition()
            try await verifyTransport(device)
            do {
                _ = try await control("Seek", device, [("Unit", unit), ("Target", target)])
            } catch RendererError.soap(let code, _) where [401, 501, 701, 710, 711].contains(code) {
                lastRejection = code
                if code == 401 { break } // The renderer does not implement Seek.
                continue
            }
            // Some TVs acknowledge Seek while ignoring the target. Never advance
            // the controller's clock until the renderer actually arrives there.
            let previousDistance = previous.map { abs($0 - requestedSecond) } ?? .infinity
            for delay in [200, 400, 650, 900] {
                try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
                guard let position = try await ownedPosition(waitingForConfirmation: true) else { continue }
                let distance = abs(position - requestedSecond)
                if distance < 0.85 || (distance <= 3 && distance < previousDistance) {
                    return position
                }
            }
            lastRejection = 0
        }
        throw RendererError.seekUnavailable(lastRejection)
    }

    private static func verifyTransport(_ target: RendererDevice) async throws {
        let current = try await device(at: target.location)
        try Task.checkCancellation()
        guard current.id == target.id, current.controlURL == target.controlURL else {
            throw RendererError.invalid(L10n.text("A different TV is responding at the previous address."))
        }
    }

    private static func control(_ name: String, _ device: RendererDevice, _ args: [(String, String)] = []) async throws -> XMLNode {
        try validate(device.controlURL, sameHostAs: device.descriptionURL)
        return try await action(name, at: device.controlURL, service: device.transportService, args: [("InstanceID", "0")] + args)
    }

    private static func action(_ name: String, at url: URL, service: String, args: [(String, String)]) async throws -> XMLNode {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(service)#\(name)\"", forHTTPHeaderField: "SOAPACTION")
        let params = args.map { "<\($0.0)>\(escape($0.1))</\($0.0)>" }.joined()
        let envelope = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:\(name) xmlns:u="\(escape(service))">\(params)</u:\(name)></s:Body></s:Envelope>
        """
        request.httpBody = Data(envelope.utf8)
        let xml = try await responseXML(request)
        guard let body = xml.find("Body"), let result = body.child(name + "Response") else {
            throw RendererError.invalid(L10n.text("Couldn't confirm that the TV completed the command."))
        }
        return result
    }

    private static func responseXML(_ request: URLRequest) async throws -> XMLNode {
        let code: Int
        var data = Data()
        do {
            let (bytes, response) = try await session.bytes(for: request)
            // Stop reading promptly when a device sends an oversized body.
            defer { bytes.task.cancel() }
            code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard response.expectedContentLength <= 512 * 1024 else { throw RendererError.invalid(L10n.text("The response from the TV was too large.")) }
            if response.expectedContentLength > 0 { data.reserveCapacity(Int(response.expectedContentLength)) }
            for try await byte in bytes {
                guard data.count < 512 * 1024 else { throw RendererError.invalid(L10n.text("The response from the TV was too large.")) }
                data.append(byte)
            }
        } catch let error as URLError {
            if error.code == .cancelled && Task.isCancelled { throw CancellationError() }
            throw RendererError.connection(error)
        }
        let xml: XMLNode
        do { xml = try XMLTree.parse(data) }
        catch { if !(200..<300).contains(code) { throw RendererError.http(code) }; throw error }
        if let fault = xml.find("Fault") {
            throw RendererError.soap(Int(fault.find("errorCode")?.value ?? "") ?? code,
                                     fault.find("errorDescription")?.value ?? fault.find("faultstring")?.value ?? "UPnP")
        }
        guard (200..<300).contains(code) else { throw RendererError.http(code) }
        return xml
    }

    private static func escape(_ raw: String) -> String {
        raw.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func mediaURL(_ raw: String?) -> URL? {
        guard let raw, !raw.isEmpty, raw != "NOT_IMPLEMENTED", let url = URL(string: raw), url.scheme != nil else { return nil }
        return url
    }

    private static func seconds(_ text: String?) -> Double? {
        guard let text else { return nil }
        // A missing component, decimal hour or exponent must not become a
        // bookmark. Accept fractional seconds and unpadded renderer clocks.
        let fields = text.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        func digits(_ value: Substring) -> Bool {
            !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) }
        }
        guard fields.count == 3, digits(fields[0]), digits(fields[1]),
              let hours = Int(fields[0]), let minutes = Int(fields[1]), minutes < 60,
              fields[2].split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).allSatisfy(digits),
              let seconds = Double(fields[2]), (0..<60).contains(seconds) else { return nil }
        let value = Double(hours) * 3600 + Double(minutes) * 60 + seconds
        return value <= Double(Int32.max) ? value : nil
    }

    private static func time(_ seconds: Double) -> String {
        let t = Int(max(0, min(seconds.rounded(.down), Double(Int32.max))))
        return String(format: "%02d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
    }

    static func validate(_ url: URL, sameHostAs origin: URL? = nil) throws {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), isLocal(host) else {
            throw RendererError.invalid(L10n.text("Streaming requires a local network address."))
        }
        if let origin, origin.host?.lowercased() != host {
            throw RendererError.invalid(L10n.text("The device provided a different address. Select the TV again."))
        }
    }

    private static func isLocal(_ host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".local.") { return true }
        var address = in_addr()
        if inet_pton(AF_INET, host, &address) == 1 {
            let n = UInt32(bigEndian: address.s_addr)
            return n >> 24 == 10 || n >> 24 == 127 || n >> 20 == 0xac1 || n >> 16 == 0xc0a8 || n >> 16 == 0xa9fe
        }
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).split(separator: "%").first.map(String.init) ?? host
        var address6 = in6_addr()
        guard inet_pton(AF_INET6, bare, &address6) == 1 else { return false }
        return withUnsafeBytes(of: address6) { b in
            (b[0] & 0xfe == 0xfc) || (b[0] == 0xfe && b[1] & 0xc0 == 0x80) ||
                (b.prefix(15).allSatisfy { $0 == 0 } && b[15] == 1)
        }
    }
}
