import AppKit
import Combine

struct EpisodeFilter: Codable, Equatable {
    var query = ""
    var unwatchedOnly = false

    private var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isActive: Bool { unwatchedOnly || !searchTerm.isEmpty }

    func matches(_ item: QueueItem) -> Bool { matches(item, term: searchTerm) }

    private func matches(_ item: QueueItem, term: String) -> Bool {
        (!unwatchedOnly || !item.watched) && (term.isEmpty || item.title.localizedStandardContains(term))
    }

    struct Entry {
        let id: UUID
        let sourceRow: Int
    }

    func entries(in items: [QueueItem]) -> [Entry] {
        let term = searchTerm
        return items.enumerated().compactMap { index, item in
            matches(item, term: term) ? Entry(id: item.id, sourceRow: index) : nil
        }
    }
}

/// Only browsing state lives here. Filtering or restoring a viewport cannot change playback or selection.
@MainActor
final class EpisodeScrollMemory: NSObject, ObservableObject {
    struct Anchor: Codable, Equatable {
        let itemID: UUID
        let offset: CGFloat
        let selection: UUID?
    }

    private struct FolderState: Codable {
        var filter = EpisodeFilter()
        var fullAnchor: Anchor?
        var filteredAnchor: Anchor?
    }

    private let defaults: UserDefaults
    private static let key = "episodeListState"
    private var states: [String: FolderState]
    private var existingFolders: Set<UUID>?
    private var dirty = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        states = defaults.data(forKey: Self.key).flatMap {
            try? PropertyListDecoder().decode([String: FolderState].self, from: $0)
        } ?? [:]
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(flush), name: NSApplication.willTerminateNotification, object: nil)
    }

    func filter(in folder: UUID?) -> EpisodeFilter {
        states[folder?.uuidString ?? "queue"]?.filter ?? EpisodeFilter()
    }

    func setFilter(_ filter: EpisodeFilter, in folder: UUID?) {
        let key = folder?.uuidString ?? "queue"
        var state = states[key] ?? FolderState()
        guard state.filter != filter else { return }
        objectWillChange.send()
        state.filter = filter
        state.filteredAnchor = nil
        states[key] = state
        scheduleSave()
    }

    func anchor(in folder: UUID?, for filter: EpisodeFilter) -> Anchor? {
        guard let state = states[folder?.uuidString ?? "queue"] else { return nil }
        if !filter.isActive { return state.fullAnchor }
        return state.filter == filter ? state.filteredAnchor : nil
    }

    func remember(_ anchor: Anchor, in folder: UUID?, for filter: EpisodeFilter) {
        if let folder, let existingFolders, !existingFolders.contains(folder) { return }
        let key = folder?.uuidString ?? "queue"
        var state = states[key] ?? FolderState()
        if filter.isActive {
            guard state.filter == filter, state.filteredAnchor != anchor else { return }
            state.filteredAnchor = anchor
        } else {
            guard state.fullAnchor != anchor else { return }
            state.fullAnchor = anchor
        }
        states[key] = state
        scheduleSave()
    }

    func discardRemovedFolders(_ folders: [SeriesFolder]) {
        let ids = Set(folders.map(\.id))
        existingFolders = ids
        let retained = states.filter { key, _ in key == "queue" || UUID(uuidString: key).map(ids.contains) == true }
        if retained.count < states.count {
            states = retained
            scheduleSave()
        }
    }

    private func scheduleSave() {
        dirty = true
        Self.cancelPreviousPerformRequests(withTarget: self, selector: #selector(flush), object: nil)
        perform(#selector(flush), with: nil, afterDelay: 0.5, inModes: [.common])
    }

    @objc func flush() {
        guard dirty, let data = try? PropertyListEncoder().encode(states) else { return }
        defaults.set(data, forKey: Self.key)
        dirty = false
    }
}
