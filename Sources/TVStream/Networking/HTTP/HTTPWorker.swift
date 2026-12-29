import Darwin
import Foundation
import Network
import OSLog

final class HTTPWorker: @unchecked Sendable {
    let queue = DispatchQueue(label: "tvstream.file-server")
    private let io = DispatchQueue(label: "tvstream.file-reader", qos: .userInitiated, attributes: .concurrent)
    private var publication: UUID?
    private var continuation: CheckedContinuation<URL, Error>?
    private var startupDeadline: DispatchSourceTimer?
    private var listener: NWListener?
    private var movie: PublishedMovie?
    private static let log = Logger(subsystem: "local.lumacast.player", category: "media-http")
    private var receivedMediaRequest = false
    private var publishedURL: URL?
    private var lastMediaSend: DispatchTime?
    private let transferClock: @Sendable () -> DispatchTime
    private var loggedFailure = false
    private var loggedTimeStart = false
    private var loggedTimeSeek = false
    var supportsTimeSeek: Bool { movie?.supportsTimeSeek == true }
    private static let requestsPerConnection = 32
    private static let idleSeconds = 5
    private static let maxHeaderBytes = 16 * 1024
    private static let headerEnd = Data([13, 10, 13, 10])
    init(transferClock: @escaping @Sendable () -> DispatchTime) {
        self.transferClock = transferClock
    }

    private final class Peer {
        let connection: NWConnection
        let timer: DispatchSourceTimer
        var header = Data()
        var seeking: Task<Void, Never>?
        var headerDeadline: DispatchTime? {
            didSet { timer.schedule(deadline: headerDeadline ?? .distantFuture, leeway: .milliseconds(100)) }
        }

        init(_ connection: NWConnection, queue: DispatchQueue) {
            self.connection = connection
            timer = DispatchSource.makeTimerSource(queue: queue)
        }

        func cancel() {
            seeking?.cancel()
            timer.cancel()
            connection.cancel()
        }
    }
    private var connections: [ObjectIdentifier: Peer] = [:]
    private let timestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()

    func isServing(_ url: URL) -> Bool {
        guard let listener, case .ready = listener.state else { return false }
        return url == publishedURL
    }

    func hasRecentMediaTransfer(at url: URL, within interval: TimeInterval) -> Bool {
        guard url == publishedURL, let lastMediaSend, interval >= 0 else { return false }
        let elapsed = transferClock().uptimeNanoseconds - lastMediaSend.uptimeNanoseconds
        return Double(elapsed) / 1_000_000_000 <= interval
    }

    func publish(id: UUID, file: URL, mimeType: String, rendererHost: String, duration: TimeInterval?,
                 continuation: CheckedContinuation<URL, Error>) {
        clear()
        self.publication = id
        self.continuation = continuation
        let timeout = DispatchSource.makeTimerSource(queue: queue)
        startupDeadline = timeout
        timeout.schedule(deadline: .now() + .seconds(10), leeway: .milliseconds(100))
        timeout.setEventHandler { [weak self] in
            self?.clear(ifMatching: id, error: FileServerError(L10n.text("Video streaming didn't start in time. Try again.")))
        }
        timeout.activate()

        // Opening a file on a sleeping disk or resolving a .local name must not
        // block revoke(), which also runs during window and application teardown.
        io.async { [weak self] in
            let setup = Result {
                let host = try Self.localAddress(to: rendererHost)
                let media = try PublishedMovie(file: file, mimeType: mimeType, duration: duration, id: id)
                return (host, media)
            }
            self?.queue.async { [weak self] in
                guard let self, self.publication == id else { return }
                do {
                    let (host, media) = try setup.get()
                    try self.listen(id: id, host: host, media: media)
                } catch let error as NWError {
                    self.clear(error: Self.networkError(error))
                } catch { self.clear(error: error) }
            }
        }
    }

    private func listen(id: UUID, host: String, media: PublishedMovie) throws {
        // Let TCP detect a disconnected client even when its last write is
        // suspended. A paused TV that still acknowledges packets may resume.
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 120
        tcp.keepaliveInterval = 15
        tcp.keepaliveCount = 3
        tcp.connectionDropTime = 90
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: .any)
        let listener = try NWListener(using: parameters)
        self.movie = media
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, self.publication == id, self.connections.count < 48 else {
                connection.cancel()
                return
            }
            self.accept(connection, movie: media)
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, self.publication == id else { return }
            switch state {
            case .ready:
                guard let continuation = self.continuation, let port = listener?.port else { return }
                var components = URLComponents()
                components.scheme = "http"
                components.host = host.contains(":") ? "[\(host)]" : host
                components.port = Int(port.rawValue)
                components.path = media.path
                guard let url = components.url else {
                    self.clear(error: FileServerError(L10n.text("Couldn't create a link to the video. Try again."))); return
                }
                self.startupDeadline?.cancel()
                self.startupDeadline = nil
                self.continuation = nil
                self.publishedURL = url
                continuation.resume(returning: url)
            case .failed(let error), .waiting(let error):
                self.clear(error: Self.networkError(error))
            default: break
            }
        }
        listener.start(queue: queue)
    }

    private static func networkError(_ error: NWError) -> FileServerError {
        let message: String
        switch error {
        case .posix(.EACCES), .posix(.EPERM):
            message = L10n.text("Allow LumaCast to access the local network in macOS Settings.")
        default:
            message = L10n.text("Couldn't start streaming. Check your Mac's network connection.")
        }
        return FileServerError(message, underlyingError: error)
    }

    func clear(ifMatching id: UUID? = nil, error: Error = CancellationError()) {
        if let id, publication != id { return }
        if movie != nil && continuation == nil && lastMediaSend == nil && !loggedFailure {
            Self.log.info("Media publication closed before sending video bytes. Received resource request: \(self.receivedMediaRequest, privacy: .public)")
        }
        receivedMediaRequest = false
        loggedTimeStart = false
        loggedTimeSeek = false
        publishedURL = nil
        lastMediaSend = nil
        loggedFailure = false
        publication = nil
        startupDeadline?.cancel()
        startupDeadline = nil
        continuation?.resume(throwing: error)
        continuation = nil
        listener?.cancel()
        listener = nil
        for peer in connections.values { peer.cancel() }
        connections.removeAll()
        movie = nil
    }

    private func accept(_ connection: NWConnection, movie: PublishedMovie) {
        let key = ObjectIdentifier(connection)
        let peer = Peer(connection, queue: queue)
        connections[key] = peer
        peer.timer.setEventHandler { [weak self, weak peer] in
            guard let peer, let deadline = peer.headerDeadline, deadline <= .now() else { return }
            self?.finish(peer.connection)
        }
        peer.timer.activate()
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .failed, .cancelled: self.finish(connection)
            default: break
            }
        }
        connection.start(queue: queue)
        beginRequest(connection, movie: movie, pending: Data(), eof: false, requestsLeft: Self.requestsPerConnection)
    }

    private func finish(_ connection: NWConnection) {
        connections.removeValue(forKey: ObjectIdentifier(connection))?.cancel()
    }

    private func beginRequest(_ connection: NWConnection, movie: PublishedMovie, pending: Data, eof: Bool,
                              requestsLeft: Int) {
        guard let peer = connections[ObjectIdentifier(connection)] else { return }
        let seconds = requestsLeft == Self.requestsPerConnection ? 12 : Self.idleSeconds
        peer.headerDeadline = .now() + .seconds(seconds)
        receiveHeader(peer, movie: movie, chunk: pending, eof: eof, requestsLeft: requestsLeft)
    }

    private func receiveHeader(_ peer: Peer, movie: PublishedMovie, chunk: Data, eof: Bool, requestsLeft: Int) {
        let connection = peer.connection
        // Keep one buffer across receives. Only the last three bytes of an
        // incomplete header can participate in a newly arrived CRLF pair.
        let start = max(0, peer.header.count - (Self.headerEnd.count - 1))
        peer.header.append(chunk)
        if let end = peer.header.range(of: Self.headerEnd, in: start..<peer.header.endIndex) {
            peer.headerDeadline = nil
            if end.lowerBound > Self.maxHeaderBytes { emptyResponse(connection, status: "431 Request Header Fields Too Large"); return }
            let header = String(decoding: peer.header[..<end.lowerBound], as: UTF8.self)
            let pending = Data(peer.header[end.upperBound...])
            peer.header = Data()
            respond(connection, movie: movie, header: header, pending: pending, eof: eof, requestsLeft: requestsLeft)
        } else if peer.header.count >= Self.maxHeaderBytes + Self.headerEnd.count {
            peer.headerDeadline = nil
            emptyResponse(connection, status: "431 Request Header Fields Too Large")
        } else if eof {
            finish(connection)
        } else {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
                guard let self, self.connections[ObjectIdentifier(connection)] != nil else { return }
                if error != nil { self.finish(connection); return }
                self.receiveHeader(peer, movie: movie, chunk: data ?? Data(), eof: complete, requestsLeft: requestsLeft)
            }
        }
    }

    private func respond(_ connection: NWConnection, movie: PublishedMovie, header: String, pending: Data, eof: Bool,
                         requestsLeft: Int) {
        let response = HTTPMediaResponse.plan(for: movie, header: header)
        if let timeRequest = response.timeRequest {
            if timeRequest.fromBeginning {
                if !loggedTimeStart { Self.log.info("Receiver requested the beginning by time"); loggedTimeStart = true }
            } else if !loggedTimeSeek {
                loggedTimeSeek = true
                Self.log.info("Receiver requested a time seek. Byte range present: \(timeRequest.includesBytes, privacy: .public). Transport seek available: \(movie.supportsTimeSeek, privacy: .public)")
            }
        }
        if let requested = response.requestedTime, let peer = connections[ObjectIdentifier(connection)] {
            // Bound simultaneous metadata probes. Byte requests can continue while a TV seeks.
            if connections.values.filter({ $0.seeking != nil }).count >= 2 {
                emptyResponse(connection, status: "503 Service Unavailable")
                return
            }
            peer.headerDeadline = .now() + .seconds(24)
            peer.seeking = Task { [weak self] in
                let slice = try? await movie.timedSlice(requested)
                guard let self, !Task.isCancelled else { return }
                queue.async { [weak self] in
                    guard let self, let peer = connections[ObjectIdentifier(connection)] else { return }
                    peer.seeking = nil
                    peer.headerDeadline = nil
                    let answer = slice.map { HTTPMediaResponse.plan(for: movie, header: header, timed: $0) } ?? response
                    send(answer, over: connection, movie: movie, pending: pending, eof: eof, requestsLeft: requestsLeft)
                }
            }
            return
        }
        send(response, over: connection, movie: movie, pending: pending, eof: eof, requestsLeft: requestsLeft)
    }

    private func send(_ response: HTTPMediaResponse, over connection: NWConnection, movie: PublishedMovie,
                      pending: Data, eof: Bool, requestsLeft: Int) {
        if response.status.hasPrefix("200") || response.status.hasPrefix("206") {
            receivedMediaRequest = true
        } else if !loggedFailure && (response.status.hasPrefix("406") || response.status.hasPrefix("416")) {
            loggedFailure = true
            Self.log.notice("Media request refused: \(response.status, privacy: .public)")
        }
        // Leave capacity for a new seek even when many clients have finished
        // small probes and leave their HTTP/1.1 sockets idle.
        let reuse = response.permitsConnectionReuse && (!eof || !pending.isEmpty) &&
            requestsLeft > 1 && connections.count <= 8
        let finished = {
            if reuse {
                self.beginRequest(connection, movie: movie, pending: pending, eof: eof, requestsLeft: requestsLeft - 1)
            } else {
                self.finish(connection)
            }
        }
        sendHeaders(connection, status: response.status, fields: response.fields, keepAlive: reuse,
                    final: response.bodyLength == 0 && !reuse) {
            if response.bodyLength == 0 { finished() }
            else {
                let transfer = BodyTransfer(movie: movie, connection: connection, response: response,
                                            closeAfter: !reuse, completion: finished)
                self.pump(transfer)
            }
        }
    }

    private func emptyResponse(_ connection: NWConnection, status: String) {
        sendHeaders(connection, status: status, fields: ["Content-Length: 0"], keepAlive: false, final: true) {
            self.finish(connection)
        }
    }

    private func sendHeaders(_ connection: NWConnection, status: String, fields: [String], keepAlive: Bool,
                             final: Bool, completion: @escaping () -> Void) {
        let connectionHeader = keepAlive ? "Connection: keep-alive" : "Connection: close"
        let header = (["HTTP/1.1 \(status)", "Date: \(timestamp.string(from: Date()))", connectionHeader] + fields + ["", ""]).joined(separator: "\r\n")
        connection.send(content: Data(header.utf8), contentContext: final ? .finalMessage : .defaultMessage,
                        isComplete: true, completion: .contentProcessed { [weak self] error in
            guard let self, self.connections[ObjectIdentifier(connection)] != nil else { return }
            if error != nil { self.finish(connection) } else { completion() }
        })
    }

    /// State belongs to the listener queue. One chunk may be in TCP and one
    /// may be on disk or waiting for TCP; a slow reader cannot queue the film.
    private final class BodyTransfer {
        static let chunkSize = 256 * 1024
        let movie: PublishedMovie
        let connection: NWConnection
        let closeAfter: Bool
        let completion: () -> Void
        var offset: Int64
        var unread: Int64
        var reading = false
        var sending = false
        var ready: Data?

        init(movie: PublishedMovie, connection: NWConnection, response: HTTPMediaResponse,
             closeAfter: Bool, completion: @escaping () -> Void) {
            self.movie = movie
            self.connection = connection
            self.closeAfter = closeAfter
            self.completion = completion
            offset = response.start
            unread = response.bodyLength
        }
    }

    private func pump(_ transfer: BodyTransfer) {
        let connection = transfer.connection
        guard connections[ObjectIdentifier(connection)] != nil else { return }
        if !transfer.sending, let data = transfer.ready {
            transfer.sending = true
            transfer.ready = nil
            let final = transfer.unread == 0
            connection.send(content: data, contentContext: final && transfer.closeAfter ? .finalMessage : .defaultMessage,
                            isComplete: true, completion: .contentProcessed { [weak self] error in
                guard let self, self.connections[ObjectIdentifier(connection)] != nil else { return }
                if error != nil { self.finish(connection); return }
                if self.lastMediaSend == nil { Self.log.info("First video bytes sent on the media connection") }
                self.lastMediaSend = self.transferClock()
                transfer.sending = false
                if final { transfer.completion() } else { self.pump(transfer) }
            })
        }
        guard !transfer.reading, transfer.ready == nil, transfer.unread > 0 else { return }
        let offset = transfer.offset
        let count = Int(min(transfer.unread, Int64(BodyTransfer.chunkSize)))
        transfer.reading = true
        io.async { [weak self] in
            let chunk = Result { try transfer.movie.read(at: offset, count: count) }
            self?.queue.async { [weak self] in
                guard let self, self.connections[ObjectIdentifier(connection)] != nil else { return }
                transfer.reading = false
                switch chunk {
                case .success(let data):
                    transfer.ready = data
                    transfer.offset += Int64(data.count)
                    transfer.unread -= Int64(data.count)
                    self.pump(transfer)
                case .failure(let error):
                    if !self.loggedFailure {
                        self.loggedFailure = true
                        RuntimeLog.shared.record("http.read", code: (error as NSError).code)
                        Self.log.error("Could not read the published video for the media connection")
                    }
                    self.finish(connection)
                }
            }
        }
    }

    /// A connected UDP socket asks the kernel for the route's source address without sending a datagram.
    static func localAddress(to host: String) throws -> String {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP
        var first: UnsafeMutablePointer<addrinfo>?
        let plainHost = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !plainHost.isEmpty, getaddrinfo(plainHost, "9", &hints, &first) == 0, let first else {
            throw FileServerError(L10n.text("Couldn't determine the TV's address. Select the TV again."))
        }
        defer { freeaddrinfo(first) }
        var routeError: POSIXErrorCode?
        var candidate: UnsafeMutablePointer<addrinfo>? = first
        while let current = candidate {
            let value = current.pointee
            candidate = value.ai_next
            let fd = socket(value.ai_family, value.ai_socktype, value.ai_protocol)
            if fd < 0 { routeError = POSIXErrorCode(rawValue: errno); continue }
            defer { Darwin.close(fd) }
            guard Darwin.connect(fd, value.ai_addr, value.ai_addrlen) == 0 else {
                routeError = POSIXErrorCode(rawValue: errno)
                continue
            }
            var local = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            var address = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let ok: Bool = withUnsafeMutablePointer(to: &local) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                    getsockname(fd, socketAddress, &length) == 0 &&
                    getnameinfo(socketAddress, length, &address, socklen_t(address.count), nil, 0, NI_NUMERICHOST) == 0
                }
            }
            if ok { return String(cString: address) }
        }
        if let routeError, routeError == .EPERM || routeError == .EACCES { throw networkError(.posix(routeError)) }
        throw FileServerError(L10n.text("Your Mac can't reach the TV. Make sure both are on the same network."),
                              underlyingError: routeError.map { POSIXError($0) })
    }
}
