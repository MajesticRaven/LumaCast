import Darwin
import Foundation
import dnssd

final class LocalRequests: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 6
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config, delegate: LocalRequests(), delegateQueue: nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Verify an explicitly entered receiver's numeric address and local DNS name
/// before rewriting an absolute service URL back to the entered host.
final class LocalReceiverHost: @unchecked Sendable {
    static func areAliases(_ first: String, _ second: String) async throws -> Bool {
        let a = Address(first), b = Address(second)
        if let a, let b { return a == b }
        guard let address = a ?? b else { return false }
        let name = a == nil ? first : second
        guard name == "localhost" || name.hasSuffix(".local") || name.hasSuffix(".local.") else { return false }
        return try await LocalReceiverHost(address: address).matches(name)
    }

    private struct Address: Equatable {
        let family: sa_family_t
        let bytes: Data
        let scope: UInt32

        init?(_ host: String) {
            let numeric = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            var hints = addrinfo()
            hints.ai_flags = AI_NUMERICHOST
            var addresses: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(numeric, nil, &hints, &addresses) == 0, let addresses else { return nil }
            defer { freeaddrinfo(addresses) }
            self.init(UnsafePointer(addresses.pointee.ai_addr))
        }

        init?(_ address: UnsafePointer<sockaddr>) {
            family = address.pointee.sa_family
            switch Int32(family) {
            case AF_INET:
                let value = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee
                bytes = withUnsafeBytes(of: value.sin_addr) { Data($0) }
                scope = 0
            case AF_INET6:
                let value = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in6.self).pointee
                bytes = withUnsafeBytes(of: value.sin6_addr) { Data($0) }
                scope = value.sin6_scope_id
            default: return nil
            }
        }
    }

    private let expected: Address
    private let queue = DispatchQueue(label: "local.lumacast.receiver-host", qos: .utility)
    private var service: DNSServiceRef?
    private var continuation: CheckedContinuation<Bool, Never>?
    private var finished = false
    private var matchedAddress = false
    private var foundDifferentAddress = false

    private init(address: Address) { expected = address }

    private func matches(_ name: String) async throws -> Bool {
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { wait in
                queue.async { [self] in
                    guard !finished else { wait.resume(returning: false); return }
                    continuation = wait
                    start(name)
                }
            }
        } onCancel: {
            queue.async { [self] in finish(false) }
        }
        try Task.checkCancellation()
        return result
    }

    private func start(_ name: String) {
        let protocolMask = Int32(expected.family) == AF_INET ? kDNSServiceProtocol_IPv4 : kDNSServiceProtocol_IPv6
        var lookup: DNSServiceRef?
        let result = DNSServiceGetAddrInfo(&lookup, 0, 0, UInt32(protocolMask), name, {
            _, flags, _, error, _, address, _, context in
            guard let context else { return }
            let pending = Unmanaged<LocalReceiverHost>.fromOpaque(context).takeUnretainedValue()
            guard error == kDNSServiceErr_NoError else { pending.finish(false); return }
            if flags & UInt32(kDNSServiceFlagsAdd) != 0, let address, let resolved = Address(address) {
                if resolved == pending.expected { pending.matchedAddress = true }
                else { pending.foundDifferentAddress = true }
            }
            // A name can return several addresses in one batch. Do not accept
            // its first match while another address is still being delivered.
            if flags & UInt32(kDNSServiceFlagsMoreComing) == 0 {
                pending.finish(pending.matchedAddress && !pending.foundDifferentAddress)
            }
        }, Unmanaged.passUnretained(self).toOpaque())
        guard result == kDNSServiceErr_NoError, let lookup else { finish(false); return }
        service = lookup
        guard DNSServiceSetDispatchQueue(lookup, queue) == kDNSServiceErr_NoError else { finish(false); return }
        queue.asyncAfter(deadline: .now() + .seconds(2)) { [weak self] in self?.finish(false) }
    }

    private func finish(_ match: Bool) {
        guard !finished else { return }
        finished = true
        if let service { DNSServiceRefDeallocate(service) }
        service = nil
        let waiting = continuation
        continuation = nil
        waiting?.resume(returning: match)
    }
}
