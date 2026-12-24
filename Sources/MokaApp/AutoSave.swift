import AppKit
import MokaCore

/// PhpStorm-style auto-save.
extension ProjectWindowController {

    // MARK: Auto-save

    func installAutoSave() {
        autoSaveObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.autoSaveAll() }
        }
    }

    func autoSaveAll() {
        guard settings.autoSave else { return }
        for c in contexts.values { for d in c.documents where mayAutoSave(d) { save(d) } }
    }

    /// Has edits to save that the user is not being asked about, nor has said not to save, and no other version on disk
    /// to choose about.
    private func mayAutoSave(_ doc: Document) -> Bool {
        doc.isDirty && !isAskingToSave && !doc.isGivenUp && !didShutdown && isSettled(doc)
    }

    func isSettled(_ doc: Document) -> Bool { !noteConflict(doc) && doc.diskConflict == nil }

    /// Saves for a command that needs the file on disk. False when there is another version there and the user has yet to
    /// choose, in the bar over the file.
    func saveIfSettled(_ doc: Document) -> Bool {
        guard doc.isDirty else { return true }
        guard isSettled(doc) else { NSSound.beep(); return false }
        save(doc)
        return true
    }

    /// ⌘S and Save All. Another version on disk brings up its bar, and saving again keeps mine. Where that bar cannot be
    /// seen nothing has been asked yet: those files stay unsaved, and are named.
    func saveAsked(_ docs: [Document]) {
        var unsaved: [Document] = []
        for doc in docs {
            if doc.reloadFromDiskIfClean() { documentReloaded(doc); continue }
            let isAnswer = doc.diskConflict != nil && isInSight(doc)
            if isAnswer || isSettled(doc) { save(doc) } else if !isInSight(doc) { unsaved.append(doc) }
        }
        guard !unsaved.isEmpty else { return }
        NSSound.beep()
        statusBar.progress.stringValue = Self.notSaved(unsaved)
    }

    static func notSaved(_ docs: [Document]) -> String {
        "Not saved, as it changed on disk too: " + docs.map(\.name).sorted().joined(separator: ", ")
    }

    /// Its tab is the one shown in a pane that is not covered by something else, so its bar is too.
    private func isInSight(_ doc: Document) -> Bool {
        guard let current else { return false }
        let shown = sideEditor.map { [($0.area, current.activeDocument?.path)] } ?? editorAreas.map { ($1, current.panes.selected(in: $0)) }
        return shown.contains { area, path in path == doc.path && area.window != nil && !area.isCovered && !area.isHiddenOrHasHiddenAncestor }
    }

    /// Notices another version on disk under edits not saved yet, and shows the bar that asks which one stays; or takes
    /// the bar away when that version is gone again. True when there is a conflict that was not there before.
    @discardableResult
    func noteConflict(_ doc: Document) -> Bool {
        let had = doc.diskConflict != nil
        guard had ? doc.settleConflict() : doc.noteAgentWriteIfDirty(by: likelyWriter(of: doc.path, otherwise: "another program")) else { return false }
        if current?.documents.contains(where: { $0 === doc }) == true { refreshEditorArea() }
        return !had
    }

    func autoSave(_ doc: Document?) {
        guard settings.autoSave, let doc, mayAutoSave(doc) else { return }
        save(doc)
    }

    /// Saves after a pause in typing (PhpStorm saves on idle too).
    func scheduleIdleSave(_ doc: Document) {
        guard settings.autoSave else { return }
        idleSaveTasks[doc.path]?.cancel()
        idleSaveTasks[doc.path] = Task { [weak self, weak doc] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard !Task.isCancelled, let doc else { return }
            self?.autoSave(doc)
        }
    }
}
