import AppKit
import MokaCore
import MokaGitUI

/// PhpStorm-style auto-save and GitLens-style inline blame for the caret line.
extension ProjectWindowController {

    // MARK: Auto-save

    func installAutoSave() {
        autoSaveObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.autoSaveAll() }
        }
    }

    func autoSaveAll() {
        guard settings.autoSave else { return }
        for c in contexts.values { for d in c.documents where d.isDirty { save(d) } }
    }

    func autoSave(_ doc: Document?) {
        guard settings.autoSave, let doc, doc.isDirty else { return }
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

    // MARK: Inline blame

    func loadBlame(_ doc: Document) {
        guard settings.inlineBlame, repository != nil else { return }
        let path = doc.path
        Task {
            let lines = (try? await BlameController.blame(path: path)) ?? []
            var map: [Int: BlameLine] = [:]
            for l in lines { map[l.line] = l }
            blameCache[path] = map
            if current.activeDocument?.path == path { updateBlame() }
        }
    }

    func updateBlame() {
        guard settings.inlineBlame, let d = current.activeDocument, !d.isDirty,
              let b = blameCache[d.path]?[d.editor.cursorPosition.line] else {
            statusBar.blame.stringValue = ""
            return
        }
        if b.sha.hasPrefix("0000000") { statusBar.blame.stringValue = "Not committed yet"; return }
        let ago = RelativeDateTimeFormatter().localizedString(for: b.date, relativeTo: Date())
        statusBar.blame.stringValue = "\(b.author), \(ago) · \(b.summary.prefix(60))"
        statusBar.blame.toolTip = "\(b.sha) \(b.author) \(b.date)\n\(b.summary)"
    }
}
