import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension PlayerStore {
    var importVideosTitle: String {
        selectedFolderID == nil ? L10n.text("Add videos to queue") : L10n.text("Add videos to folder")
    }
}

@MainActor
func videoOpenPanel(for store: PlayerStore, replacing: UUID? = nil) -> NSOpenPanel {
    let panel = NSOpenPanel()
    let importing = replacing == nil
    panel.title = importing ? store.importVideosTitle : L10n.text("Locate File")
    panel.prompt = importing ? L10n.text("Add") : L10n.text("Choose")
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = importing
    panel.canChooseDirectories = importing
    panel.allowedContentTypes = importing ? QueueImporter.videoTypes + [.folder] : QueueImporter.videoTypes
    if importing {
        panel.message = L10n.text("Choose videos or folders. Videos in the selected folders are imported once.")
    }
    panel.resolvesAliases = true
    return panel
}

@MainActor
func pickFiles(store: PlayerStore, replacing: UUID? = nil) {
    let panel = videoOpenPanel(for: store, replacing: replacing)
    let destination = store.displayedQueue
    panel.begin { response in
        guard response == .OK else { return }
        if let replacing, let first = panel.urls.first {
            store.relink(replacing, to: first, in: destination)
        } else {
            store.add(panel.urls, in: destination)
        }
    }
}

@MainActor
func pickSubtitle(for item: QueueItem, store: PlayerStore) {
    let panel = NSOpenPanel()
    panel.title = L10n.text("Choose Subtitle File")
    panel.prompt = L10n.text("Choose")
    panel.allowedContentTypes = [UTType(filenameExtension: "srt") ?? .plainText]
    panel.directoryURL = item.url.deletingLastPathComponent()
    panel.begin { response in
        if response == .OK, let url = panel.url { store.setExternalSubtitle(url, for: item.id) }
    }
}

@MainActor
func importDrop(_ providers: [NSItemProvider], into store: PlayerStore) -> Bool {
    guard store.selectedFolder?.directoryURL == nil else { return false }
    let targetFolder = store.displayedQueue
    let files = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
    guard !files.isEmpty else { return false }
    Task { @MainActor in
        var urls: [URL] = []
        for provider in files {
            let url: URL? = await withCheckedContinuation { continuation in
                provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                    continuation.resume(returning: data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) })
                }
            }
            if let url, url.isFileURL { urls.append(url) }
        }
        store.add(urls, in: targetFolder)
    }
    return true
}
