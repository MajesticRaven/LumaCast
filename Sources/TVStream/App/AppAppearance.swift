import AppKit
import Combine

enum AppTheme: String, CaseIterable {
    case dark, light, system

    var title: String {
        switch self {
        case .dark: return L10n.text("Dark")
        case .light: return L10n.text("Light")
        case .system: return L10n.text("System")
        }
    }

    fileprivate var appearance: NSAppearance? {
        switch self {
        case .dark: return NSAppearance(named: .darkAqua)
        case .light: return NSAppearance(named: .aqua)
        case .system: return nil
        }
    }
}

@MainActor
final class AppearanceSettings: ObservableObject {
    private let defaults: UserDefaults
    private static let themeKey = "appearanceTheme"
    private weak var application: NSApplication?

    @Published var theme: AppTheme {
        didSet {
            guard theme != oldValue else { return }
            defaults.set(theme.rawValue, forKey: Self.themeKey)
            application?.appearance = theme.appearance
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        theme = defaults.string(forKey: Self.themeKey).flatMap(AppTheme.init(rawValue:)) ?? .dark
    }

    func apply(to application: NSApplication) {
        self.application = application
        application.appearance = theme.appearance
    }
}
