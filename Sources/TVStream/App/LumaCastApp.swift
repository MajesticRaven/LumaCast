import AppKit
import SwiftUI

@main
struct LumaCastApp: App {
    @NSApplicationDelegateAdaptor(LumaCastDelegate.self) private var delegate

    var body: some Scene {
        Window("LumaCast", id: "player") {
            if !delegate.store.persistence.inUseByAnotherInstance {
                PlayerWindow(store: delegate.store)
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
