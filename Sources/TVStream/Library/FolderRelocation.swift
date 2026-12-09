import Foundation

struct FolderRelocationQuestion: Identifiable {
    let id: UUID
    let folderID: UUID
    let destination: URL
    let missing: Set<UUID>
    let lostResume: UUID?
    let message: String
}

extension PlayerStore {
    func cancelRelocation() {
        relocationProbe?.stop()
        relocationProbe = nil
        relocationToken = nil
        relocationQuestion = nil
    }

    func answerRelocation(_ question: FolderRelocationQuestion, accept: Bool) {
        guard relocationToken == question.id else { return }
        cancelRelocation()
        if accept, let folder = folders.first(where: { $0.id == question.folderID }) {
            inspectRelocation(folder, to: question.destination, approved: question)
        }
    }

    // The current folder stays live while the candidate is scanned and while the
    // person decides. Confirmation triggers a fresh scan against the latest library.
    func inspectRelocation(_ folder: SeriesFolder, to destination: URL, approved: FolderRelocationQuestion? = nil) {
        cancelRelocation()
        guard let old = folder.directoryURL else { return }
        let token = UUID()
        relocationToken = token
        let relocation = SeriesReconciliation.Relocation(from: old, to: destination, userSelected: true)
        relocationProbe = SeriesDirectoryMonitor(url: destination) { [weak self] snapshot in
            guard let self, self.relocationToken == token else { return }
            self.relocationProbe?.stop()
            self.relocationProbe = nil
            guard let index = self.folders.firstIndex(where: { $0.id == folder.id && $0.directoryURL == old }) else {
                self.cancelRelocation()
                return
            }
            guard let snapshot, snapshot.unreadableSubtrees.isEmpty else {
                self.cancelRelocation()
                self.message = L10n.text("Couldn’t read the selected folder. The original folder link was kept.")
                return
            }
            let previous = self.queues[folder.id] ?? []
            let change = SeriesReconciliation(previous: previous, snapshot: snapshot, seeds: [:], preferredSeed: nil, relocation: relocation)
            let missing = change?.removed ?? []
            if !previous.isEmpty && missing.count == previous.count {
                self.cancelRelocation()
                self.message = L10n.text("The selected folder doesn’t contain the previous episodes. Select the folder for this series.")
                return
            }
            let lost = self.resumeItem(in: folder.id).flatMap { missing.contains($0.id) ? $0 : nil }
            let accepted = approved.map { missing.isSubset(of: $0.missing) && (lost == nil || lost?.id == $0.lostResume) } ?? false
            if !missing.isEmpty && !accepted {
                var text = L10n.text("This removes the missing videos and their viewing history from “\(folder.name)” (\(missing.count) affected). The files will stay on disk.")
                if let lost {
                    let position = Duration.seconds(lost.position).formatted(.time(pattern: lost.position >= 3600 ? .hourMinuteSecond : .minuteSecond))
                    text += " " + L10n.text("The saved position for “\(lost.title)” (\(position)) will be lost.")
                }
                self.relocationQuestion = FolderRelocationQuestion(id: token, folderID: folder.id, destination: destination,
                                                                  missing: missing, lostResume: lost?.id, message: text)
                return
            }
            self.cancelRelocation()
            self.monitors.removeValue(forKey: folder.id)?.stop()
            self.reconcile(snapshot, in: folder.id, seedFrom: nil, relocation: relocation)
            if self.folders[index].name == old.lastPathComponent { self.folders[index].name = destination.lastPathComponent }
            self.folders[index].directoryURL = destination
            self.folders[index].bookmark = FileAccess.makeBookmark(destination)
            self.folders[index].rootIdentity = snapshot.rootIdentity
            self.unavailableFolders.remove(folder.id)
            self.startMonitoring(self.folders[index])
            self.scheduleSave()
        }
    }
}
