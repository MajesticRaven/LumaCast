import AppKit
import Carbon
import Combine

@MainActor
final class LumaCastDelegate: NSObject, NSApplicationDelegate {
    let store = PlayerStore(restoreInBackground: true)
    var reopenPlayer: (() -> Void)?
    private var decidingQuit = false
    private var terminated = false
    private var openTask: Task<Void, Never>?
    let appearanceSettings = AppearanceSettings()
    private var keepAwakeActivity: NSObjectProtocol?
    private var powerObservation: AnyCancellable?
    private var pendingOpen: [URL] = []

    func applicationWillFinishLaunching(_ notification: Notification) {
        guard !store.persistence.inUseByAnotherInstance, powerObservation == nil else { return }
        RuntimeLog.shared.start()
        if store.libraryWarning != nil { RuntimeLog.shared.record("library.open") }
        appearanceSettings.apply(to: NSApplication.shared)
        DispatchQueue.global(qos: .utility).async { RemuxWorkspace.cleanAbandonedRuns() }
        powerObservation = store.keepAwakeMode
            .combineLatest(store.streamingWork)
            .map { mode, streaming in
                switch mode {
                case .whileOpen: return true
                case .whileStreaming: return streaming
                case .system: return false
                }
            }
            .removeDuplicates()
            .sink { [weak self] in self?.setKeepAwake($0) }
    }

    private func setKeepAwake(_ active: Bool) {
        if active && keepAwakeActivity == nil {
            keepAwakeActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled],
                reason: L10n.text("LumaCast is keeping the Mac and display awake")
            )
        } else if !active, let keepAwakeActivity {
            ProcessInfo.processInfo.endActivity(keepAwakeActivity)
            self.keepAwakeActivity = nil
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard store.persistence.inUseByAnotherInstance else { return }
        DispatchQueue.main.async { [self] in
            // Finder can send its first open-documents event during launch.
            let owner = store.persistence.ownerPID.flatMap(NSRunningApplication.init(processIdentifier:))
            if let owner, owner.bundleIdentifier == Bundle.main.bundleIdentifier,
               owner.processIdentifier != getpid() {
                do {
                    if !pendingOpen.isEmpty { try forward(pendingOpen, to: owner) }
                    NSApplication.shared.yieldActivation(to: owner)
                    owner.activate()
                } catch { showOtherInstanceNotice() }
            } else { showOtherInstanceNotice() }
            NSApplication.shared.terminate(nil)
        }
    }

    private func forward(_ urls: [URL], to owner: NSRunningApplication) throws {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenDocuments),
                                           targetDescriptor: NSAppleEventDescriptor(processIdentifier: owner.processIdentifier),
                                           returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        let files = NSAppleEventDescriptor.list()
        for (i, url) in urls.enumerated() { files.insert(NSAppleEventDescriptor(fileURL: url), at: i + 1) }
        event.setParam(files, forKeyword: AEKeyword(keyDirectObject))
        _ = try event.sendEvent(options: [.noReply, .neverInteract], timeout: 1)
    }

    private func showOtherInstanceNotice() {
        let alert = NSAlert()
        alert.messageText = L10n.text("The library is already open")
        alert.informativeText = L10n.text("Continue in the existing LumaCast window.")
        alert.runModal()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if store.persistence.inUseByAnotherInstance {
            pendingOpen.append(contentsOf: urls.filter(\.isFileURL))
            return
        }
        let previous = openTask
        openTask = Task { [store] in
            await previous?.value
            await store.restoreTask?.value
            let groups = await Task.detached {
                Dictionary(grouping: urls.filter(\.isFileURL)) {
                    (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                }
            }.value
            guard !store.shuttingDown, !store.persistence.incompatible else { return }
            store.openFilesFromFinder(groups[false] ?? [], directories: groups[true] ?? [])
        }
        application.activate(ignoringOtherApps: true)
    }

    func applicationDidBecomeActive(_ notification: Notification) { store.refreshLinkedFolders(afterActivation: true) }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if store.persistence.inUseByAnotherInstance || store.shuttingDown { return .terminateNow }
        guard !decidingQuit else { return .terminateLater }
        decidingQuit = true
        Task {
            await openTask?.value
            while !(await store.flushForQuit()) {
                let alert = NSAlert()
                alert.messageText = L10n.text("The latest library changes haven’t been saved.")
                alert.informativeText = store.libraryWarning ?? L10n.text("Couldn’t save changes to the library.")
                alert.addButton(withTitle: L10n.text("Stay"))
                alert.addButton(withTitle: L10n.text("Retry"))
                alert.addButton(withTitle: L10n.text("Quit Without Saving")).hasDestructiveAction = true
                switch alert.runModal() {
                case .alertSecondButtonReturn: store.retrySaving(confirmRecovery: store.persistence.recoveryPending)
                case .alertThirdButtonReturn:
                    store.shutdown(discardChanges: true)
                    sender.reply(toApplicationShouldTerminate: true)
                    return
                default:
                    decidingQuit = false
                    sender.reply(toApplicationShouldTerminate: false)
                    DispatchQueue.main.async { [reopenPlayer] in reopenPlayer?() }
                    return
                }
            }
            store.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !terminated else { return }
        terminated = true
        powerObservation = nil
        setKeepAwake(false)
        store.shutdown()
        ToolCommand.shutdown()
        RemuxWorkspace.shutdown()
        RuntimeLog.shared.flush()
    }
}
