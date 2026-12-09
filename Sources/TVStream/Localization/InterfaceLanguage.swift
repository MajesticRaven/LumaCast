import Foundation

enum InterfaceLanguage: String, CaseIterable, Identifiable {
    case english = "en"
    case russian = "ru"

    static let preferenceKey = "interfaceLanguage"

    // Keep a single language for the lifetime of the app, including AppKit
    // menus and messages that were created before the settings window opened.
    static let active = UserDefaults.standard.string(forKey: preferenceKey)
        .flatMap(Self.init(rawValue:)) ?? .english

    var id: String { rawValue }
    var locale: Locale { Locale(identifier: rawValue) }

    // Language choices are written in their own language in either interface.
    var title: String {
        switch self {
        case .english: return "English"
        case .russian: return "Русский"
        }
    }
}

enum L10n {
    static func text(_ key: String.LocalizationValue) -> String {
        String(localized: key, bundle: bundle, locale: InterfaceLanguage.active.locale)
    }

    private static let bundle: Bundle = {
        #if SWIFT_PACKAGE
        let resources = Bundle.module
        #else
        let resources = Bundle.main
        #endif
        let languages = [InterfaceLanguage.active, .english]
        for language in languages {
            if let url = resources.url(forResource: language.rawValue, withExtension: "lproj"),
               let localized = Bundle(url: url) {
                return localized
            }
        }
        return resources
    }()
}
