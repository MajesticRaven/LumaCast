import AppKit

@main @MainActor
struct AppearanceChecks {
    private static func require(_ value: Bool, _ message: String) {
        if !value {
            FileHandle.standardError.write(Data(("FAIL: " + message + "\n").utf8))
            exit(1)
        }
    }

    private static func checkOverride(_ application: NSApplication, for theme: AppTheme) {
        switch theme {
        case .system:
            require(application.appearance == nil, "System mode must release the application appearance override")
        case .dark, .light:
            let expected: NSAppearance.Name = theme == .dark ? .darkAqua : .aqua
            require(application.appearance?.bestMatch(from: [.aqua, .darkAqua]) == expected,
                    "Expected an explicit \(theme.rawValue) application appearance")
        }
    }

    static func main() {
        let arguments = CommandLine.arguments
        guard arguments.count == 5, arguments[1].hasPrefix("/"),
              let defaults = UserDefaults(suiteName: arguments[1]),
              let expected = AppTheme(rawValue: arguments[3]) else {
            require(false, "Expected isolated defaults path, stored value, launch theme and next action")
            return
        }
        let key = "appearanceTheme"
        let stored = arguments[2] == "absent" ? nil : arguments[2]
        require(defaults.string(forKey: key) == stored, "The previous process did not persist the expected value")

        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        application.appearance = NSAppearance(named: expected == .light ? .darkAqua : .aqua)
        let settings = AppearanceSettings(defaults: defaults)
        require(settings.theme == expected, "Expected \(expected.rawValue) at launch")
        settings.apply(to: application)
        checkOverride(application, for: expected)

        switch arguments[4] {
        case "invalid":
            defaults.set("invalid", forKey: key)
        case "done":
            return
        case let value:
            guard let choice = AppTheme(rawValue: value) else { require(false, "Unknown test action"); return }
            settings.theme = choice
            checkOverride(application, for: choice)
            require(defaults.string(forKey: key) == value, "Changing theme did not store the new choice")
        }
        require(defaults.synchronize(), "Cannot flush the isolated defaults before relaunch")
    }
}
