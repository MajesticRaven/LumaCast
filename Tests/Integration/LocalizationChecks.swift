import Foundation

@main
struct LocalizationChecks {
    static func main() {
        // An absolute suite keeps the launch-to-launch test in the disposable bundle's directory.
        let defaults = UserDefaults(suiteName: CommandLine.arguments[1])!
        let key = InterfaceLanguage.preferenceKey
        if let stored = defaults.string(forKey: key) {
            UserDefaults.standard.register(defaults: [key: stored])
        }

        let mode = CommandLine.arguments[2]
        let expected = InterfaceLanguage(rawValue: CommandLine.arguments[3])!
        require(InterfaceLanguage.active == expected, "Wrong interface language at startup")
        let subtitle = L10n.text("The TV didn't respond in time. Try again.")
        let title = L10n.text("Interface language")
        let fileName = "Example (2026).mkv"
        let notice = L10n.text("The file “\(fileName)” is unavailable. In Finder, check that the folder is accessible and the file is still there.")
        let one = 1, two = 2
        let singular = L10n.text("\(one) videos")
        let plural = L10n.text("\(two) videos")
        if expected == .russian {
            require(title == "Язык интерфейса" && subtitle.contains("вовремя"), "Russian UI or error was not translated")
            require(notice.contains("недоступ") && notice.contains(fileName), "Russian message or filename interpolation was lost")
            require(singular == "1 видео" && plural == "2 видео", "Russian video count was not translated")
        } else {
            require(title == "Interface language" && subtitle.contains("in time"), "English UI or error was not translated")
            require(notice.contains("unavailable") && notice.contains(fileName), "English message or filename interpolation was lost")
            require(singular == "1 video" && plural == "2 videos", "English video count does not select the correct plural form")
        }

        if mode == "save" {
            defaults.set(CommandLine.arguments[4], forKey: key)
            require(defaults.synchronize(), "Language choice was not stored")
            require(InterfaceLanguage.active == expected && L10n.text("Interface language") == title,
                    "Translation changed before reopening the app")
        }
    }

    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else {
            FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
            exit(1)
        }
    }
}
