import Darwin
import Foundation
import dnssd

/// One bounded search. Dispatch waits on the UDP socket, so a renderer that
/// takes two seconds to reply does not occupy a Swift concurrency worker.
final class SSDP: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.lumacast.ssdp", qos: .utility)
    private var continuation: AsyncThrowingStream<SSDPLocation, Error>.Continuation?
    private var reader: DispatchSourceRead?
    private var timeout: DispatchSourceTimer?
    private var locations = Set<SSDPLocation>()
    private lazy var verifier = SSDPLocationVerifier(queue: queue) { [weak self] location in
        guard let self, self.locations.insert(location).inserted else { return }
        self.continuation?.yield(location)
        if self.locations.count >= 48 { self.finish() }
    }
    private var buffer = [UInt8](repeating: 0, count: 8192)

    func responses() -> AsyncThrowingStream<SSDPLocation, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(48)) { continuation in
            queue.async { [self] in
                self.continuation = continuation
                do { try start() } catch { finish(error) }
            }
            continuation.onTermination = { [weak self] _ in self?.cancel() }
        }
    }

    func cancel() { queue.async { [self] in finish(CancellationError()) } }

    private func start() throws {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw RendererError.network(errno) }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        reader = source
        source.setCancelHandler { close(fd) }
        source.setEventHandler { [self] in receive(from: fd) }
        source.activate()
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
            throw RendererError.network(errno)
        }
        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = UInt16(1900).bigEndian
        inet_pton(AF_INET, "239.255.255.250", &dst.sin_addr)
        let targets = ["urn:schemas-upnp-org:device:MediaRenderer:1", "urn:schemas-upnp-org:service:AVTransport:1"]
        var sent = false
        var failure = Int32(ENETUNREACH)
        for var interface in Self.interfaces() {
            guard setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &interface, socklen_t(MemoryLayout<in_addr>.size)) == 0 else {
                failure = errno; continue
            }
            for target in targets {
                let request = Data("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: \(target)\r\n\r\n".utf8)
                let n = request.withUnsafeBytes { payload in
                    withUnsafePointer(to: &dst) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(fd, payload.baseAddress, payload.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
                if n > 0 { sent = true } else { failure = errno }
            }
        }
        guard sent else { throw RendererError.network(failure) }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timeout = timer
        timer.schedule(deadline: .now() + .seconds(2), leeway: .milliseconds(100))
        timer.setEventHandler { [self] in finish() }
        timer.activate()
    }

    private func finish(_ error: Error? = nil) {
        verifier.stop()
        reader?.cancel()
        reader = nil
        timeout?.cancel()
        timeout = nil
        let waiting = continuation
        continuation = nil
        waiting?.finish(throwing: error)
    }

    private func receive(from fd: Int32) {
        // Bound work per callback so cancellation and the deadline run promptly.
        for _ in 0..<32 {
            var from = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = buffer.withUnsafeMutableBytes { bytes in
                withUnsafeMutablePointer(to: &from) { p in
                    p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(fd, bytes.baseAddress, bytes.count, 0, $0, &fromLen)
                    }
                }
            }
            if n < 0 {
                if errno == EINTR { continue }
                if errno != EAGAIN && errno != EWOULDBLOCK { finish(RendererError.network(errno)) }
                return
            }
            var ip = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &from.sin_addr, &ip, socklen_t(ip.count)) != nil else { continue }
            let lines = String(decoding: buffer.prefix(n), as: UTF8.self).components(separatedBy: "\r\n")
            guard lines.first?.uppercased().hasPrefix("HTTP/1.1 200") == true else { continue }
            for line in lines.dropFirst() {
                let pieces = line.split(separator: ":", maxSplits: 1)
                guard pieces.count == 2, pieces[0].lowercased() == "location",
                      let url = URL(string: pieces[1].trimmingCharacters(in: .whitespacesAndNewlines)) else { continue }
                verifier.consider(url, from: String(cString: ip))
                if continuation == nil { return }
            }
        }
    }

    private static func interfaces() -> [in_addr] {
        var addresses: [in_addr] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&list) == 0 {
            defer { freeifaddrs(list) }
            var cursor = list
            while let entry = cursor {
                cursor = entry.pointee.ifa_next
                let flags = Int32(bitPattern: entry.pointee.ifa_flags)
                guard flags & IFF_UP != 0, flags & IFF_MULTICAST != 0, flags & IFF_LOOPBACK == 0,
                      let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == AF_INET else { continue }
                let ipv4 = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                if !addresses.contains(where: { $0.s_addr == ipv4.s_addr }) { addresses.append(ipv4) }
            }
        }
        return addresses.isEmpty ? [in_addr(s_addr: INADDR_ANY)] : addresses
    }
}

/// Keep discovery and subsequent requests on the IPv4 address that sent the UDP reply.
struct SSDPLocation: Hashable, Sendable {
    let url: URL
    var advertisedHost: String?

    func endpoint(_ candidate: URL) throws -> URL {
        var endpoint = candidate
        if let advertisedHost, candidate.host?.lowercased() == advertisedHost,
           var parts = URLComponents(url: candidate, resolvingAgainstBaseURL: true) {
            parts.host = url.host
            if let pinned = parts.url { endpoint = pinned }
        }
        try UPnP.validate(endpoint, sameHostAs: url)
        return endpoint
    }
}

/// Called only on the search's serial queue. Its two-second deadline cancels
/// outstanding mDNS requests along with the UDP socket.
final class SSDPLocationVerifier {
    private let queue: DispatchQueue
    private let deliver: (SSDPLocation) -> Void
    private var pending: [DNSServiceRef: SSDPLocation] = [:]

    init(queue: DispatchQueue, deliver: @escaping (SSDPLocation) -> Void) {
        self.queue = queue
        self.deliver = deliver
    }

    func consider(_ advertised: URL, from sender: String) {
        guard let host = advertised.host?.lowercased() else { return }
        if host == sender {
            guard (try? UPnP.validate(advertised)) != nil else { return }
            deliver(SSDPLocation(url: advertised))
            return
        }
        let name = host.hasSuffix(".") ? String(host.dropLast()) : host
        let singleLabel = !name.isEmpty && name.utf8.count <= 63 && name.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == 45
        } && !name.allSatisfy(\.isNumber)
        guard singleLabel || name.hasSuffix(".local") || name.hasSuffix(".home.arpa"),
              pending.count < 48, var parts = URLComponents(url: advertised, resolvingAgainstBaseURL: true) else { return }
        parts.host = sender
        guard let pinned = parts.url, (try? UPnP.validate(pinned)) != nil,
              !pending.values.contains(where: { $0.url == pinned && $0.advertisedHost == host }) else { return }

        var service: DNSServiceRef?
        let result = DNSServiceGetAddrInfo(&service, 0, 0, UInt32(kDNSServiceProtocol_IPv4), host, {
            service, flags, _, error, _, addr, _, context in
            guard let service, let context, error == kDNSServiceErr_NoError, flags & UInt32(kDNSServiceFlagsAdd) != 0,
                  let addr, addr.pointee.sa_family == AF_INET else { return }
            let verifier = Unmanaged<SSDPLocationVerifier>.fromOpaque(context).takeUnretainedValue()
            let address = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
            guard let location = verifier.pending[service], let sender = location.url.host,
                  address.s_addr == inet_addr(sender) else { return }
            verifier.pending.removeValue(forKey: service)
            DNSServiceRefDeallocate(service)
            verifier.deliver(location)
        }, Unmanaged.passUnretained(self).toOpaque())
        guard result == kDNSServiceErr_NoError, let service else { return }
        guard DNSServiceSetDispatchQueue(service, queue) == kDNSServiceErr_NoError else {
            DNSServiceRefDeallocate(service)
            return
        }
        pending[service] = SSDPLocation(url: pinned, advertisedHost: host)
    }

    func stop() {
        for service in pending.keys { DNSServiceRefDeallocate(service) }
        pending.removeAll()
    }
}
