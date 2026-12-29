import Foundation

enum CheckError: Error { case failure(String) }

// Test doubles keep playback state transitions reproducible without touching a television.
struct SSDPLocation: Hashable {
    let url: URL
    var advertisedHost: String?
}
struct RendererDevice: Identifiable, Hashable {
    let id: String, name: String, model: String
    let descriptionURL: URL, controlURL: URL
    var advertisedHost: String?
    var location: SSDPLocation { SSDPLocation(url: descriptionURL, advertisedHost: advertisedHost) }
    var isSamsungTV: Bool { model == "S92C" }
}
struct RendererStatus {
    var state: String
    var position: Double?, duration: Double?, uri: URL?
    var playbackError = false
}
enum RendererError: Error {
    case seekUnavailable(Int), soap(Int, String)

    var isCancellation: Bool { false }
    var diagnosticCode: Int? {
        switch self {
        case .soap(let code, _), .seekUnavailable(let code): return code
        }
    }
}
@MainActor enum UPnP {
    static var refuseSeek = false
    static var seekClockOffset: Double = 0
    static var addressedChecks = 0
    static var holdNextVerification = false
    static var heldVerification: CheckedContinuation<Void, Never>?
    static var delayNextLoad = false
    static var rejectLoads = 0
    static var didLoad: ((String) -> Void)?
    static var requiredMIME: String?
    static var nextLoadError: Error?
    static var nextPlayError: Error?
    static var failNextDecoder = false
    static var firstReportAfterNextPlay: RendererStatus?
    private static var pendingPlayReport: RendererStatus?
    private static var delayPlayingURI = false
    private static var waitingForPlay = false
    private static var missingURIReports = 0
    static let endpoint = URL(string: "http://127.0.0.1:8300/renderer")!
    static let receiver = RendererDevice(id: "test:tv", name: "Test OLED", model: "S92C", descriptionURL: endpoint, controlURL: endpoint)
    static var multicastVisible = true
    static var holdDiscoveryOpen = false
    static var addressedReceiver: RendererDevice?
    static var addressTimeout = false
    static var online = true
    static var actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
    static var commands: [String] = []
    static func discover(onDevice: (@Sendable (RendererDevice) async -> Void)? = nil) async throws -> [RendererDevice] {
        let found = online && multicastVisible ? [receiver] : []
        for device in found { await onDevice?(device) }
        while holdDiscoveryOpen { try await Task.sleep(nanoseconds: 10_000_000) }
        return found
    }
    static func device(at location: SSDPLocation) async throws -> RendererDevice {
        try await device(at: location.url)
    }
    static func device(at url: URL) async throws -> RendererDevice {
        if addressTimeout { throw URLError(.timedOut) }
        guard online, url == endpoint || url == addressedReceiver?.descriptionURL else { throw URLError(.notConnectedToInternet) }
        addressedChecks += 1
        if holdNextVerification {
            holdNextVerification = false
            // Model a receiver lookup that finishes even after its caller cancels.
            await withCheckedContinuation { heldVerification = $0 }
            heldVerification = nil
        }
        return addressedReceiver ?? receiver
    }
    static func protocols(_ device: RendererDevice) async throws -> String { "http-get:*:video/mp4:*" }
    static func status(_ device: RendererDevice) async throws -> RendererStatus {
        guard online else { throw URLError(.networkConnectionLost) }
        if let report = pendingPlayReport {
            pendingPlayReport = nil
            return report
        }
        if missingURIReports > 0 {
            missingURIReports -= 1
            return RendererStatus(state: "TRANSITIONING", position: nil, duration: nil, uri: nil)
        }
        return actual
    }
    static func load(_ d: RendererDevice, url: URL, title: String, mime: String, duration: Double?, byteCount: Int64? = nil, timeSeek: Bool = false) async throws {
        waitingForPlay = delayNextLoad
        delayPlayingURI = delayNextLoad
        delayNextLoad = false
        commands.append("load " + title)
        didLoad?(title)
        if let error = nextLoadError {
            nextLoadError = nil
            throw error
        }
        actual = RendererStatus(state: "STOPPED", position: 0, duration: duration, uri: url)
        if rejectLoads > 0 {
            rejectLoads -= 1
            throw RendererError.soap(716, "Resource rejected")
        }
        if let requiredMIME, mime != requiredMIME { throw RendererError.soap(714, "Illegal MIME type") }
    }
    static func play(_ d: RendererDevice) async throws {
        if waitingForPlay {
            waitingForPlay = false
            missingURIReports = 2
            throw RendererError.soap(701, "Transition not available")
        }
        commands.append("play")
        if let error = nextPlayError {
            nextPlayError = nil
            throw error
        }
        pendingPlayReport = firstReportAfterNextPlay
        firstReportAfterNextPlay = nil
        if delayPlayingURI {
            delayPlayingURI = false
            missingURIReports = 2
        }
        if failNextDecoder {
            failNextDecoder = false
            actual.playbackError = true
            actual.state = "STOPPED"
        } else {
            actual.state = "PLAYING"
        }
    }
    static func pause(_ d: RendererDevice) async throws { commands.append("pause"); actual.state = "PAUSED_PLAYBACK" }
    static func stop(_ d: RendererDevice) async throws { commands.append("stop"); actual.state = "STOPPED" }
    static func seek(_ d: RendererDevice, seconds: Double, expectedURI: URL) async throws -> Double {
        if refuseSeek { throw RendererError.seekUnavailable(701) }
        guard actual.uri == expectedURI else { throw CheckError.failure("foreign seek") }
        let confirmed = seconds + seekClockOffset
        commands.append("seek")
        actual.position = confirmed
        return confirmed
    }
}
