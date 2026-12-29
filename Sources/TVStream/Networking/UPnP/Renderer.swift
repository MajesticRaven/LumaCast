import Darwin
import Foundation

struct RendererDevice: Identifiable, Hashable, Codable, Sendable {
    var id: String
    var name: String
    var model: String
    var descriptionURL: URL
    var controlURL: URL
    var connectionURL: URL?
    var transportService = "urn:schemas-upnp-org:service:AVTransport:1"
    var connectionService = "urn:schemas-upnp-org:service:ConnectionManager:1"
    var manufacturer: String?
    var advertisedHost: String?

    var location: SSDPLocation { SSDPLocation(url: descriptionURL, advertisedHost: advertisedHost) }

    var isSamsungTV: Bool {
        func carriesBrand(_ text: String) -> Bool {
            text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains("samsung")
        }
        if let manufacturer, !manufacturer.isEmpty { return carriesBrand(manufacturer) }
        // Saved descriptors from older versions do not have a manufacturer.
        return model.uppercased().contains("S92C") || carriesBrand(model) || carriesBrand(name)
    }
}

struct RendererStatus: Sendable {
    let state: String
    let position: Double?
    let duration: Double?
    let uri: URL?
    var playbackError = false
}

enum RendererError: LocalizedError {
    case invalid(String)
    case soap(Int, String)
    case seekUnavailable(Int)
    case http(Int)
    case network(Int32)

    case connection(URLError)

    var isCancellation: Bool {
        if case .connection(let error) = self { return error.code == .cancelled }
        return false
    }

    var diagnosticCode: Int? {
        switch self {
        case .soap(let code, _), .seekUnavailable(let code), .http(let code): return code
        case .network(let code): return Int(code)
        case .connection(let error): return error.errorCode
        case .invalid: return nil
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalid(let text):
            return text
        case .soap(let code, _):
            // Keep the receiver's code and vendor text in the error for
            // recovery decisions. The TV's own text may be unlocalized.
            switch code {
            case 401: return L10n.text("The TV doesn't support this command.")
            case 701: return L10n.text("The TV isn't ready yet. Try again.")
            case 704, 714: return L10n.text("The TV doesn't support this video format.")
            case 710: return L10n.text("The TV doesn't support seeking in this video.")
            case 711: return L10n.text("The TV can't seek to this point. Choose a different time.")
            case 716: return L10n.text("The TV couldn't open the video from your Mac.")
            default: return L10n.text("The TV rejected the command.")
            }
        case .seekUnavailable(let code):
            switch code {
            case 0: return L10n.text("The TV didn't confirm the seek.")
            case 701: return L10n.text("The TV isn't ready to seek yet. Try again.")
            case 711: return L10n.text("The TV can't seek to this point. Choose a different time.")
            default: return L10n.text("The TV doesn't support seeking in this video.")
            }
        case .http(401), .http(403):
            return L10n.text("The TV denied access.")
        case .http(404):
            return L10n.text("The TV's address is outdated or incorrect. Select the TV again.")
        case .http:
            return L10n.text("The TV couldn't complete the request. Try again.")
        case .network(EACCES), .network(EPERM):
            return L10n.text("Allow LumaCast to access the local network in macOS Settings.")
        case .network:
            return L10n.text("Couldn't look for TVs. Check your Mac's network connection.")
        case .connection(let error):
            switch error.code {
            case .timedOut:
                return L10n.text("The TV didn't respond in time. Try again.")
            case .cancelled:
                return L10n.text("The request to the TV was canceled.")
            case .badURL, .unsupportedURL:
                return L10n.text("Check the TV's address.")
            case .networkConnectionLost:
                return L10n.text("The connection to the TV was lost.")
            default:
                return L10n.text("Couldn't connect to the TV. Make sure your Mac and TV are on the same network.")
            }
        }
    }
}
