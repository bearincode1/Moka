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
}
