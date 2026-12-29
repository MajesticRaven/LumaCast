import AppKit
import SwiftUI

@main
struct LumaCastApp: App {
    @NSApplicationDelegateAdaptor(LumaCastDelegate.self) private var delegate

    var body: some Scene {
        Window("LumaCast", id: "player") {
            if !delegate.store.persistence.inUseByAnotherInstance {
                LibraryWindow(store: delegate.store, delegate: delegate)
                    .environment(\.locale, InterfaceLanguage.active.locale)
            }
        }
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1120, height: 710)
        .commands {
            QueueCommands(store: delegate.store)
            PlaybackCommands(store: delegate.store)
        }

        Settings {
            AppearanceSettingsView(settings: delegate.appearanceSettings, store: delegate.store)
                .environment(\.locale, InterfaceLanguage.active.locale)
        }
    }
}

private struct LibraryWindow: View {
    @ObservedObject var store: PlayerStore
    let delegate: LumaCastDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        content.onAppear {
            let open = openWindow
            delegate.reopenPlayer = { open(id: "player") }
        }
    }

    @ViewBuilder private var content: some View {
        if store.restoring {
            ProgressView(L10n.text("Opening library…"))
                .frame(minWidth: 855, minHeight: 510)
        } else {
            PlayerWindow(store: store)
                .disabled(!store.canEditLibrary)
                .safeAreaInset(edge: .top) {
                    if let warning = store.libraryWarning {
                        HStack {
                            Label(warning, systemImage: "exclamationmark.triangle")
                                .textSelection(.enabled)
                            Spacer()
                            if store.persistence.recoveryPending && store.persistence.canRecoverBackup {
                                Button(L10n.text("Use Backup")) { store.retrySaving(confirmRecovery: true) }
                            } else if !store.persistence.incompatible && !store.persistence.recoveryPending {
                                Button(L10n.text("Retry")) { store.retrySaving() }
                            }
                        }
                        .padding(10).background(.bar)
                    }
                }
        }
    }
}
