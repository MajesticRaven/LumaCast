import Foundation
import os

struct FileServerError: LocalizedError {
    let message: String
    let underlyingError: Error?

    init(_ message: String, underlyingError: Error? = nil) {
        self.message = message
        self.underlyingError = underlyingError
    }
    var errorDescription: String? { message }
}

/// One publication exposes one read-only file on the interface used to reach the renderer.
final class FileServer: @unchecked Sendable {
    private let worker: HTTPWorker

    init(transferClock: @escaping @Sendable () -> DispatchTime = { .now() }) {
        worker = HTTPWorker(transferClock: transferClock)
    }

    func publish(file: URL, mimeType: String, rendererHost: String, duration: TimeInterval? = nil) async throws -> URL {
        try Task.checkCancellation()
        let id = UUID()
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            let url = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                worker.queue.async {
                    guard !cancelled.withLock({ $0 }) else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.worker.publish(id: id, file: file, mimeType: mimeType, rendererHost: rendererHost,
                                        duration: duration, continuation: continuation)
                }
            }
            // Cancellation can arrive just before the queue receives the publication.
            if Task.isCancelled {
                worker.queue.sync { worker.clear(ifMatching: id) }
                throw CancellationError()
            }
            return url
        } onCancel: {
            cancelled.withLock { $0 = true }
            self.worker.queue.async { self.worker.clear(ifMatching: id) }
        }
    }

    func revoke() { worker.queue.sync { worker.clear() } }
    func stop() { revoke() }
    var supportsTimeSeek: Bool { worker.queue.sync { worker.supportsTimeSeek } }

    /// A completed media-body write distinguishes active delivery from an idle
    /// listener or a receiver merely probing the URL with HEAD.
    func hasRecentMediaTransfer(at url: URL, within interval: TimeInterval) -> Bool {
        worker.queue.sync { worker.hasRecentMediaTransfer(at: url, within: interval) }
    }

    /// Check the published token and the current route before resuming a receiver after a network change.
    func isReachable(at url: URL, from rendererHost: String) async throws -> Bool {
        guard worker.queue.sync(execute: { worker.isServing(url) }),
              let host = url.host(percentEncoded: false) else { return false }
        // Resolving a .local name can take time. Keep it off the queue serving the video.
        let current = try await Task.detached(priority: .utility) { try HTTPWorker.localAddress(to: rendererHost) }.value
        try Task.checkCancellation()
        return current == host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            && worker.queue.sync { worker.isServing(url) }
    }

    deinit {
        let worker = worker
        worker.queue.async { worker.clear() }
    }
}
