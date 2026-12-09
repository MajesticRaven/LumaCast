import AppKit
import SwiftUI

struct FolderBrowseButton: NSViewRepresentable {
    let onChoose: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onChoose: onChoose) }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: L10n.text("Browse…"), target: context.coordinator, action: #selector(Coordinator.browse(_:)))
        button.setAccessibilityIdentifier("browse-linked-folder")
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.onChoose = onChoose
    }

    static func dismantleNSView(_ button: NSButton, coordinator: Coordinator) {
        coordinator.cancel()
    }

    @MainActor
    final class Coordinator: NSObject {
        var onChoose: (URL) -> Void
        private var panel: NSOpenPanel?

        init(onChoose: @escaping (URL) -> Void) { self.onChoose = onChoose }

        @objc func browse(_ button: NSButton) {
            // The editor is itself a sheet. Its button identifies the correct
            // window even when another LumaCast window is main or key.
            guard panel == nil, let editor = button.window, editor.attachedSheet == nil else { return }
            let picker = NSOpenPanel()
            picker.title = L10n.text("Choose a folder on your Mac")
            picker.prompt = L10n.text("Choose")
            picker.canChooseDirectories = true
            picker.canChooseFiles = false
            picker.allowsMultipleSelection = false
            panel = picker
            picker.beginSheetModal(for: editor) { [weak self, weak picker] response in
                guard let self, let picker, panel === picker else { return }
                panel = nil
                if response == .OK, let url = picker.url { onChoose(url) }
            }
        }

        func cancel() {
            let current = panel
            panel = nil
            current?.cancel(nil)
        }
    }
}
