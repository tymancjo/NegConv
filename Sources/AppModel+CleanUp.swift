import AppKit

/// Clean Up Roll: move the frames that weren't picked out of the roll folder.
extension AppModel {
    var cleanUpPlan: CleanUpPlan {
        CleanUpPlan(files: files, picked: rollPicked, panoramas: panoramaFrames, originals: originals)
    }

    /// Off without picks: everything would go.
    var canCleanUp: Bool { !pickedFiles.isEmpty && !isExporting && !isAnalysing }

    func showCleanUpSheet() {
        guard canCleanUp else { return }
        flushSaves()
        cleanUpSelection = nil
        isCleanUpSheetShown = true
    }

    private func cleanUpItems(_ urls: [URL]) -> [CleanUpMover.Item] {
        urls.map { CleanUpMover.Item(main: $0, companions: [Sidecar.url(for: $0)]) }
    }

    /// Size on disk of every frame with its edit file.
    func cleanUpSizes() async -> [URL: Int64] {
        let items = cleanUpItems(files)
        return await Task.detached(priority: .userInitiated) {
            Dictionary(uniqueKeysWithValues: items.map { ($0.main, $0.byteCount) })
        }.value
    }

    /// Move everything that isn't picked, or needed by a picked panorama.
    func cleanUp(to destination: CleanUpMover.Destination) async -> CleanUpMover.Outcome? {
        let plan = cleanUpPlan
        guard let folder = folderURL, canCleanUp, plan.canRun else { return nil }
        flushSaves()                     // the edit files travel along: write what is pending
        let items = cleanUpItems(plan.goes)
        let outcome = await Task.detached(priority: .userInitiated) {
            CleanUpMover.run(items, in: folder, to: destination)
        }.value
        if folderURL == folder { removeFromRoll(Set(outcome.moved)) }
        return outcome
    }

    /// Keys while the sheet is open: P picks / unpicks the tile, ← → move along. Everything else is
    /// left to the sheet, and nothing reaches the editor behind it.
    func handleCleanUpKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, !isCleaningUp,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return false }
        switch event.keyCode {
        case 123, 124:
            guard !cleanUpOrder.isEmpty else { return false }
            let step = event.keyCode == 124 ? 1 : -1
            let i = cleanUpSelection.flatMap { cleanUpOrder.firstIndex(of: $0) }.map { $0 + step } ?? 0
            cleanUpSelection = cleanUpOrder[min(max(i, 0), cleanUpOrder.count - 1)]
            return true
        default:
            guard event.charactersIgnoringModifiers?.lowercased() == "p", let url = cleanUpSelection else { return false }
            if !event.isARepeat { togglePicked(url) }
            return true
        }
    }
}
