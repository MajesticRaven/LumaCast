import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main @MainActor
struct FolderBrowserChecks {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func wait<T>(_ description: String, _ get: () -> T?) async throws -> T {
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let value = get() { return value }
            try await Task.sleep(nanoseconds: 35_000_000)
        }
        throw Failure(description)
    }

    // Use only this window's in-process AppKit accessibility objects.
    static func element(in window: NSWindow, role: NSAccessibility.Role,
                        title: String? = nil, identifier: String? = nil) -> AnyObject? {
        var queue: [Any] = [window]
        var seen = Set<ObjectIdentifier>()
        while !queue.isEmpty {
            let object = queue.removeLast() as AnyObject
            guard seen.insert(ObjectIdentifier(object)).inserted,
                  let roleValue = object.accessibilityRole?() else { continue }
            if roleValue == role,
               identifier == nil || object.accessibilityIdentifier?() == identifier,
               title == nil || object.accessibilityLabel?() == title || object.accessibilityTitle?() == title { return object }
            queue.append(contentsOf: object.accessibilityChildren?() ?? [])
        }
        return nil
    }

    @MainActor private final class MenuObserver: NSObject {
        var menu: NSMenu?

        @objc func opened(_ note: Notification) {
            guard let opened = note.object as? NSMenu else { return }
            menu = opened
            opened.perform(#selector(NSMenu.cancelTrackingWithoutAnimation), with: nil, afterDelay: 0, inModes: [.eventTracking])
        }
    }

    static func openedMenu(press: () -> Void) async throws -> NSMenu {
        let observer = MenuObserver()
        NotificationCenter.default.addObserver(observer, selector: #selector(MenuObserver.opened(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
        defer { NotificationCenter.default.removeObserver(observer) }
        press()
        return try await wait("The native menu did not open") { observer.menu }
    }

    static func addMenu(in window: NSWindow, importTitle: String) async throws -> NSMenu {
        let button: NSPopUpButton = try await wait("Missing add menu") {
            let cell = element(in: window, role: .menuButton, identifier: "add-videos-menu") as? NSCell
            return cell?.controlView as? NSPopUpButton
        }
        let menu = try await openedMenu { button.performClick(nil) }
        guard menu.items.map(\.title).filter({ !$0.isEmpty }) == [importTitle, "Подключить папку с автообновлением…"] else {
            throw Failure("Add menu did not distinguish one-time import and live folder connection")
        }
        return menu
    }

    static func checkSubtitlePicker(in window: NSWindow, store: PlayerStore, fixture: URL) async throws {
        guard let otherID = store.selectedItem?.id else { throw Failure("Missing initial episode selection") }
        store.add([fixture])
        let episode = try await wait("Multi-language fixture was not imported") { store.items.first { $0.url == fixture } }
        store.selection = episode.id
        _ = try await wait("Subtitle metadata did not load") { store.selectedItem?.info?.subtitleTracks.first }
        let picker = try await wait("Missing native subtitle language picker") {
            element(in: window, role: .popUpButton, identifier: "file-subtitle-language")
        }
        let menu = try await openedMenu { _ = picker.accessibilityPerformPress?() }
        let titles = menu.items.map(\.title).filter { !$0.isEmpty }
        guard titles == ["Авто", "Русский", "Русский · Отдельные реплики", "Английский · №3", "Английский · №4", "Дорожка №5"] else {
            throw Failure("Expected distinct names for tagged, forced, duplicate and untagged tracks; got \(titles)")
        }
        let chosen = menu.indexOfItem(withTitle: "Русский · Отдельные реплики")
        menu.performActionForItem(at: chosen)
        _ = try await wait("Picker did not save the selected stream index") { store.item(episode.id)?.subtitleIndex == 2 ? true : nil }
        guard store.item(episode.id)?.subtitlesEnabled == false else { throw Failure("Preparing a choice unexpectedly enabled subtitles") }
        store.selection = otherID
        guard store.selectedItem?.subtitleIndex == nil else { throw Failure("Track choice leaked to another episode") }
        store.selection = episode.id
        guard store.selectedItem?.subtitleIndex == 2 else { throw Failure("Track choice lost on episode switch") }
        print("PASS native subtitle language choice, forced and duplicate languages, preselected while off, scoped to episode")
    }

    static func checkSelectedMovieControls(in window: NSWindow, store: PlayerStore) async throws {
        let movie = store.items[0], series = store.items[1], fresh = store.items[2]
        movie.position = 2033
        series.position = 312
        store.loadingRequest = nil
        store.currentID = nil
        store.phase = .idle
        store.resumeItems[store.displayedQueue] = series.id
        store.selection = movie.id

        func button(_ identifier: String, _ title: String? = nil) async throws -> AnyObject {
            try await wait("Missing " + identifier) { element(in: window, role: .button, title: title, identifier: identifier) }
        }
        _ = try await button("resume-selected-episode", "Продолжить с 33:53")
        let banner = try await button("resume-folder-playback")
        guard banner.accessibilityHelp?() == "Продолжить «\(series.title)» с 5:12" else {
            throw Failure("The folder reminder should still refer to the last series")
        }
        store.selection = fresh.id
        _ = try await button("play-selected-episode")
        guard element(in: window, role: .button, identifier: "restart-selected-episode") == nil else {
            throw Failure("A fresh movie unexpectedly offers both choices")
        }
        store.selection = movie.id
        let restart = try await button("restart-selected-episode", "С начала")
        // Keep discovery entirely local. Capture the request before any receiver I/O.
        let url = URL(string: "http://127.0.0.1:9/unused")!
        let receiver = RendererDevice(id: "test:movie", name: "Movie test TV", model: "", descriptionURL: url, controlURL: url)
        store.devices = [receiver]
        store.discovering = true
        var request: PlayerStore.StartRequest?
        let observation = store.$phase.sink { phase in
            if phase == .preparing { request = store.loadingRequest }
        }
        defer { observation.cancel(); store.discovering = false }
        _ = restart.accessibilityPerformPress?()
        _ = try await wait("Restart did not open the device picker") { store.devicePickerVisible ? true : nil }
        store.selection = series.id
        guard movie.position == 2033 else { throw Failure("Choosing a receiver erased the movie bookmark") }
        let choose = try await wait("Missing fixture TV in device picker") {
            NSApp.windows.lazy.compactMap { element(in: $0, role: .button, title: receiver.name) }.first
        }
        _ = choose.accessibilityPerformPress?()
        let captured = try await wait("Picking the TV did not start the movie") { request }
        guard captured.id == movie.id && captured.fromBeginning else {
            throw Failure("Changing selection while picking the TV changed the restart target or mode")
        }
        print("PASS selected movie time and restart, independent folder reminder and stable device-picker intent")
    }

    static func checkSettings(in root: URL) async throws {
        let store = PlayerStore(libraryURL: root.appendingPathComponent("settings-fixture.json"))
        defer { store.shutdown() }
        guard let folder = store.createFolder(named: "Folder A") else { throw Failure("Missing settings test folder") }
        store.selectFolder(folder)
        store.add([root.appendingPathComponent("Settings 1.mkv"), root.appendingPathComponent("Settings 2.mkv")])
        _ = try await wait("Settings fixtures did not import") { store.items.count == 2 ? true : nil }
        let common = try await store.commonTracks(in: folder, ids: store.items.map(\.id))
        guard let english = common.audio.first, let russian = common.subtitles.first,
              common.audio.count == 1, common.subtitles.count == 1 else { throw Failure("Missing common tracks in settings fixture") }
        func mount<Content: View>(_ content: Content, width: CGFloat, height: CGFloat) -> NSWindow {
            let window = NSWindow(contentViewController: NSHostingController(rootView: content))
            window.isReleasedWhenClosed = false
            window.setFrame(NSRect(x: -2200, y: 0, width: width, height: height), display: true)
            window.orderBack(nil)
            return window
        }
        func choose(in window: NSWindow, _ identifier: String, _ title: String, titles: [String]? = nil) async throws {
            let picker = try await wait("Missing native settings control: " + identifier) {
                element(in: window, role: .popUpButton, identifier: identifier)
                    ?? element(in: window, role: .menuButton, identifier: identifier)
            }
            let menu = try await openedMenu {
                if let cell = picker as? NSCell, let button = cell.controlView as? NSPopUpButton {
                    button.performClick(nil)
                } else {
                    _ = picker.accessibilityPerformPress?()
                }
            }
            let actualTitles = menu.items.map(\.title).filter { !$0.isEmpty }
            if let titles, actualTitles != titles {
                throw Failure("Unexpected folder menu options: \(actualTitles)")
            }
            let index = menu.indexOfItem(withTitle: title)
            guard index >= 0 else { throw Failure("Missing \(title) in \(identifier)") }
            menu.performActionForItem(at: index)
            await Task.yield()
            window.displayIfNeeded()
        }
        let original = store.preferences
        let appearance = AppearanceSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let global = mount(AppearanceSettingsView(settings: appearance, store: store), width: 550, height: 470)
        defer {
            global.close()
            store.setFolderSettings(.init(), in: folder)
            store.preferences = original
        }
        try await choose(in: global, "preferred-subtitle-language", "Украинский")
        try await choose(in: global, "resume-rewind", ResumeRewind.tenSeconds.title)
        try await choose(in: global, "next-episode", NextEpisodeMode.afterCountdown.title)
        try await choose(in: global, "watched-rule", WatchedRule.lastTwoMinutes.title)
        try await choose(in: global, "keep-awake", KeepAwakeMode.system.title)
        let preferences = store.preferences
        guard preferences.subtitleLanguage == "uk", preferences.resumeRewind == .tenSeconds,
              preferences.nextEpisode == .afterCountdown, preferences.watchedRule == .lastTwoMinutes,
              preferences.keepAwake == .system else { throw Failure("Global settings did not retain all five choices") }
        let reportURL = Bundle.main.resourceURL!.appendingPathComponent("LumaCastBuild.plist")
        let report = try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: reportURL))
        let diagnostics = try await wait("Missing build diagnostics") {
            element(in: global, role: .staticText, identifier: "build-diagnostics")
        }
        let text = (diagnostics as? any NSAccessibilityProtocol)?.accessibilityValue() as? String ?? ""
        guard report.count >= 8, report.values.allSatisfy({ text.contains($0) }) else {
            throw Failure("Settings omitted a build revision, source or tool diagnostic")
        }
        global.orderOut(nil)

        let local = mount(FolderPlaybackSettingsView(store: store, queue: folder, name: "Folder A"), width: 510, height: 360)
        defer { local.close() }
        local.makeKeyAndOrderFront(nil)
        local.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        try await choose(in: local, "folder-subtitle-language", "Русский", titles: ["Как в приложении · Украинский", "Русский"])
        try await choose(in: local, "folder-next-episode", NextEpisodeMode.stop.title)
        try await choose(in: local, "folder-audio-language", "Английский", titles: ["Авто", "Английский"])
        guard store.folderPlaybackSettings[folder] == FolderPlaybackSettings(nextEpisode: .stop, audioTrack: FolderTrack(english), subtitleTrack: FolderTrack(russian)),
              store.folderPlaybackSettings[PlayerStore.rootQueue] == nil, store.preferences == preferences else {
            throw Failure("A folder edit overwrote a sibling field, another queue, or a global setting")
        }
        try await choose(in: local, "folder-subtitle-language", "Как в приложении · Украинский")
        try await choose(in: local, "folder-next-episode", "Как в приложении · " + NextEpisodeMode.afterCountdown.title)
        guard store.folderPlaybackSettings[folder] == FolderPlaybackSettings(audioTrack: FolderTrack(english)) else {
            throw Failure("Folder settings did not return to inherited values independently")
        }
        // A failed read is not proof that the user's saved choice is missing.
        let broken = root.appendingPathComponent("Damaged.mkv")
        try Data([0]).write(to: broken)
        defer { try? FileManager.default.removeItem(at: broken) }
        store.add([broken])
        let retry = try await wait("Missing Retry after failed folder scan") {
            element(in: local, role: .button, title: L10n.text("Retry"))
        }
        local.displayIfNeeded()
        let menu = try await wait("Missing audio menu after failed scan") {
            element(in: local, role: .popUpButton, identifier: "folder-audio-language")
                ?? element(in: local, role: .menuButton, identifier: "folder-audio-language")
        }
        // A SwiftUI AccessibilityNode can expose the AppKit selector without
        // declaring NSAccessibilityProtocol conformance.
        let selector = NSSelectorFromString("accessibilityValue")
        guard let node = menu as? NSObject, node.responds(to: selector) else { throw Failure("Missing track value") }
        let saved = node.perform(selector)?.takeUnretainedValue() as? String
        guard saved == "Английский", store.folderPlaybackSettings[folder]?.audioTrack == FolderTrack(english) else {
            throw Failure("Expected saved track name, value=\(saved ?? "nil") type=\(type(of: menu))")
        }
        try Data(contentsOf: root.appendingPathComponent("Settings 1.mkv")).write(to: broken, options: .atomic)
        guard retry.accessibilityPerformPress?() == true else { throw Failure("Could not activate track retry") }
        _ = try await wait("Folder retry did not recover") {
            store.trackCache[store.items.last!.id] != nil && element(in: local, role: .button, title: L10n.text("Retry")) == nil ? true : nil
        }
        local.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        try await choose(in: local, "folder-audio-language", "Английский", titles: ["Авто", "Английский"])
        print("PASS native settings menus, build diagnostics, independent overrides, inheritance and named-track retry")
        fflush(stdout)
    }

    static func browseButton(in view: NSView?) -> NSButton? {
        guard let view else { return nil }
        if let button = view as? NSButton, button.title == "Обзор…" { return button }
        for child in view.subviews {
            if let button = browseButton(in: child) { return button }
        }
        return nil
    }

    static func control<T: NSView>(_ type: T.Type, in view: NSView?, matching: @escaping (T) -> Bool = { _ in true }) -> T? {
        guard let view else { return nil }
        if let control = view as? T, matching(control) { return control }
        return view.subviews.lazy.compactMap { control(type, in: $0, matching: matching) }.first
    }

    static func run(in root: URL) async throws {
        let store = PlayerStore(libraryURL: root.appendingPathComponent("library.json"))
        defer { store.shutdown() }
        let parent = store.createFolder(named: "Test library")!
        try await checkSettings(in: root)
        store.selectFolder(nil)
        let item = UUID()
        // Exercise the player window's active-session UI without connecting to a receiver.
        store.currentID = item
        store.duration = 100
        store.position = 23
        store.phase = .playing
        let directory = root.appendingPathComponent("Folder picker fixture ", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Folder picker fixture"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let window = NSWindow(contentViewController: NSHostingController(rootView: PlayerWindow(store: store)))
        window.title = "FolderBrowserChecks"
        window.isReleasedWhenClosed = false
        window.setFrame(NSRect(x: -2200, y: 0, width: 960, height: 600), display: true)
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(nanoseconds: 250_000_000)
        let importTitle = "Добавить видео в очередь…"
        let mainMenu = try await addMenu(in: window, importTitle: importTitle)
        mainMenu.performActionForItem(at: mainMenu.indexOfItem(withTitle: importTitle))
        let mixed = try await wait("Import did not open the system file picker") {
            NSApp.windows.compactMap { $0 as? NSOpenPanel }.first(where: \.isVisible)
        }
        guard mixed.allowsMultipleSelection, mixed.canChooseDirectories, mixed.canChooseFiles,
              mixed.allowedContentTypes.contains(.movie), mixed.allowedContentTypes.contains(.folder) else {
            throw Failure("One-time import must accept movies and directories together")
        }
        mixed.cancel(nil)
        _ = try await wait("Cancel did not close the import picker") { mixed.isVisible ? nil : true }
        store.selectFolder(parent)
        _ = try await wait("Manual collection did not become visible") {
            element(in: window, role: .button, title: "Добавить видео в подборку…")
        }
        let menu = try await addMenu(in: window, importTitle: "Добавить видео в подборку…")
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Подключить папку с автообновлением…"))
        let editor = try await wait("Player window did not present the Connect Folder sheet") { window.attachedSheet }
        func control(_ title: String) async throws -> AnyObject {
            try await wait("Missing button: " + title) { element(in: editor, role: .button, title: title) }
        }
        let connect = try await control("Подключить")
        guard connect.isAccessibilityEnabled?() == false else { throw Failure("An empty path enabled Connect") }
        func browse() async throws -> NSOpenPanel {
            let button = try await control("Обзор…")
            if let nativeButton = browseButton(in: editor.contentView) { nativeButton.performClick(nil) }
            else { _ = button.accessibilityPerformPress?() }
            let panel = try await wait("Browse did not present a visible NSOpenPanel on the editor sheet") {
                (editor.attachedSheet as? NSOpenPanel).flatMap { $0.isVisible ? $0 : nil }
            }
            guard panel.sheetParent === editor, panel.canChooseDirectories, !panel.canChooseFiles,
                  !panel.allowsMultipleSelection else { throw Failure("Unexpected picker owner or selection policy") }
            return panel
        }
        let first = try await browse()
        first.cancel(nil)
        _ = try await wait("Cancel did not return to the original editor") {
            window.attachedSheet === editor && editor.attachedSheet == nil && !first.isVisible ? true : nil
        }
        guard (try await control("Подключить")).isAccessibilityEnabled?() == false, store.folders.count == 1 else {
            throw Failure("Cancelling an empty picker changed the editor or library")
        }
        let second = try await browse()
        second.directoryURL = directory
        _ = try await wait("The system picker did not navigate to the temporary folder") {
            second.directoryURL?.standardizedFileURL.resolvingSymlinksInPath() == directory.standardizedFileURL.resolvingSymlinksInPath() ? true : nil
        }
        let selected = try await wait("The system picker did not retain its current folder") { second.directoryURL }
        second.cancel(nil)
        _ = try await wait("The second picker did not close") { editor.attachedSheet == nil ? true : nil }
        // macOS prohibits programmatic OK on a system Open panel. Exercise the URL
        // handoff on the same mounted form and drive explicit Connect through its UI.
        guard let coordinator = browseButton(in: editor.contentView)?.target as? FolderBrowseButton.Coordinator else {
            throw Failure("Missing URL callback from the mounted browser button")
        }
        coordinator.onChoose(selected)
        let ready: AnyObject = try await wait("The selected folder did not populate the form and enable Connect") {
            guard editor.attachedSheet == nil, let field = element(in: editor, role: .textField),
                  let path = (field as? any NSAccessibilityProtocol)?.accessibilityValue() as? String, !path.isEmpty,
                  URL(fileURLWithPath: path).resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path,
                  let button = element(in: editor, role: .button, title: "Подключить"), button.isAccessibilityEnabled?() == true else { return nil }
            return button
        }
        guard store.folders.count == 1, ready.accessibilityPerformPress?() == true else {
            throw Failure("Choosing the folder bypassed explicit Connect or the button rejected its action")
        }
        let linkedFolder: SeriesFolder = try await wait("The linked folder was not committed below the selected parent") {
            guard window.attachedSheet == nil else { return nil }
            return store.folders.first { $0.parentID == parent && $0.directoryURL?.resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path }
        }
        guard store.phase == .playing, store.position == 23, store.currentID == item else {
            throw Failure("Opening the folder browser changed the playback state")
        }
        store.selectFolder(parent)
        let replacement = videoOpenPanel(for: store, replacing: UUID())
        guard !replacement.allowsMultipleSelection, !replacement.canChooseDirectories, replacement.canChooseFiles,
              replacement.allowedContentTypes.contains(.movie), !replacement.allowedContentTypes.contains(.folder) else {
            throw Failure("Finding a moved file must only accept a single video")
        }
        let season = directory.appendingPathComponent("Season 1", isDirectory: true)
        try FileManager.default.createDirectory(at: season, withIntermediateDirectories: false)
        let looseFile = root.appendingPathComponent("E001.mp4")
        let episode = season.appendingPathComponent("E002.mp4")
        for file in [looseFile, episode, season.appendingPathComponent("E003.mp4"), season.appendingPathComponent("notes.txt")] {
            try Data([1]).write(to: file)
        }
        // The same file can be selected explicitly and through a directory in the mixed picker.
        store.add([looseFile, directory, episode], in: parent)
        _ = try await wait("Mixed selection did not add the files once in natural order") {
            store.items.map(\.title) == ["E001", "E002", "E003"] ? true : nil
        }
        try Data([1]).write(to: season.appendingPathComponent("E004.mp4"))
        _ = try await wait("Connected folder did not automatically pick up the new episode") {
            store.queues[linkedFolder.id]?.map(\.title) == ["E002", "E003", "E004"] ? true : nil
        }
        guard store.items.map(\.title) == ["E001", "E002", "E003"], store.folders.count == 2 else {
            throw Failure("One-time import unexpectedly subscribed the manual list to its source")
        }
        let preparing = store.items[1].id
        store.currentID = store.items[0].id
        store.selection = preparing
        store.loadingRequest = PlayerStore.StartRequest(id: preparing, remux: true, desiredPlaying: true)
        store.phase = .preparing
        _ = try await wait("Automatic play button remained enabled for a pending remux") {
            element(in: window, role: .button, title: "Подготовка…")?.isAccessibilityEnabled?() == false ? true : nil
        }
        store.startPlayback(of: store.items[1])
        guard store.phase == .preparing, store.loadingRequest?.remux == true else {
            throw Failure("An automatic playback request replaced the pending format")
        }
        store.selection = store.items[2].id
        _ = try await wait("An unrelated episode's subtitle attachment was disabled") {
            element(in: window, role: .button, title: "Выбрать SRT…")?.isAccessibilityEnabled?() == true ? true : nil
        }
        let search = try await wait("Missing search field") { Self.control(NSSearchField.self, in: window.contentView) }
        let table = try await wait("Missing episode table") {
            Self.control(NSTableView.self, in: window.contentView) { $0.accessibilityLabel() == "Очередь видео" }
        }
        search.stringValue = "002"
        _ = search.sendAction(search.action, to: search.target)
        _ = try await wait("Search field did not filter the episode list") { table.numberOfRows == 1 ? true : nil }
        guard store.selection == store.items[2].id, store.currentID == store.items[0].id,
              store.loadingRequest?.id == preparing else { throw Failure("Searching changed selection or playback") }
        search.stringValue = ""
        _ = search.sendAction(search.action, to: search.target)
        _ = try await wait("Clearing search did not restore the list") { table.numberOfRows == 3 ? true : nil }
        try await checkSubtitlePicker(in: window, store: store, fixture: root.appendingPathComponent("Subtitle choices.mkv"))
        try await checkSelectedMovieControls(in: window, store: store)
        print("PASS mixed import and file-only replacement pickers, deduplication, one-time import and live folder updates")
        print("PASS exact folder picker path, Cancel and reopen, parent, preparation mode, independent subtitles and native search")
    }

    static func main() {
        UserDefaults.standard.register(defaults: [InterfaceLanguage.preferenceKey: InterfaceLanguage.russian.rawValue])
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        application.finishLaunching()
        // SwiftUI populates its accessibility tree on demand. Enable it for this process only.
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(getpid()), "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        Task { @MainActor in
            do {
                try await run(in: URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
                exit(0)
            } catch {
                FileHandle.standardError.write(Data(("FAIL: " + error.localizedDescription + "\n").utf8))
                exit(1)
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 45) {
            FileHandle.standardError.write(Data("FAIL: Timed out waiting for AppKit's Open panel service\n".utf8))
            exit(1)
        }
        application.run()
    }
}
