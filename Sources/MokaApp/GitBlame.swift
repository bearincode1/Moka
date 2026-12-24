import AppKit
import MokaCore
import MokaEditor
import MokaGitUI

/// Gutter annotation text for blame lines: `dd.MM.yy Author`, with the commit in the tooltip. Uncommitted lines get
/// none.
enum BlameAnnotations {
    static func make(_ lines: [BlameLine], timeZone: TimeZone = .current) -> [Int: GutterAnnotation] {
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX"); day.dateFormat = "dd.MM.yy"; day.timeZone = timeZone
        let full = DateFormatter()
        full.dateStyle = .medium; full.timeStyle = .short; full.timeZone = timeZone
        var out: [Int: GutterAnnotation] = [:]
        for l in lines where !l.isUncommitted {
            out[l.line] = GutterAnnotation(text: "\(day.string(from: l.date)) \(l.author)",
                                           tooltip: "\(l.sha) · \(l.author) · \(full.string(from: l.date))\n\(l.summary)",
                                           group: l.fullSha.isEmpty ? l.sha : l.fullSha)
        }
        return out
    }
}

/// Git Blame plugin: the gutter annotation column, its right-click menu, the caret line's blame in the status bar and
/// the jump from a line to its commit in the Git Log. Blame runs on the editor buffer, so it follows unsaved edits.
extension ProjectWindowController {

    var blameEnabled: Bool { settings.isEnabled(.gitBlame) && !projectSettings.disabledPlugins.contains(.gitBlame) }

    /// Hooks the gutter menu and annotation clicks on every editor of `doc` (clones included) and shows its column.
    func attachBlame(_ doc: Document) {
        for e in doc.allEditors {
            e.gutterMenuProvider = { [weak self, weak doc] line, onAnnotation in
                guard let self, let doc, self.blameEnabled else { return nil }
                return self.gutterMenu(for: doc, line: line, onAnnotation: onAnnotation)
            }
            e.onGutterAnnotationClicked = { [weak self, weak doc] line in
                guard let self, let doc else { return }
                self.showBlameCommit(doc, line: line)
            }
        }
        applyBlameAnnotations(doc)
    }

    func loadBlame(_ doc: Document) {
        guard blameEnabled, repository != nil else { return }
        let path = doc.path, text = doc.text, lineCount = doc.editor.lineCount
        let generation = (blameGeneration[path] ?? 0) + 1
        blameGeneration[path] = generation
        blameRuns[path]?.cancel()
        blameRuns[path] = Task { [weak self] in
            let lines = try? await BlameController.blame(path: path, contents: text)
            guard let self, self.blameGeneration[path] == generation else { return }
            self.blameRuns[path] = nil
            self.applyBlameResult(path: path, generation: generation, lines: lines, lineCount: lineCount)
        }
    }

    /// After an edit: a blame already running is for older text, so its result is dropped; when lines moved, the
    /// cached blame is hidden until the next one, which runs once typing pauses.
    func blameTextChanged(_ doc: Document) {
        guard blameEnabled else { return }
        blameGeneration[doc.path, default: 0] += 1
        blameRuns.removeValue(forKey: doc.path)?.cancel()
        if blameCache[doc.path] != nil, blameLineCount[doc.path] != doc.editor.lineCount, !blameStale.contains(doc.path) {
            blameStale.insert(doc.path)
            applyBlameAnnotations(doc)
            if current.activeDocument === doc { updateBlame() }
        }
        scheduleBlame(doc)
    }

    /// Re-blames `doc` once typing pauses for a second.
    func scheduleBlame(_ doc: Document) {
        guard blameEnabled, settings.blameAnnotations || settings.inlineBlame else { return }
        blameTasks[doc.path]?.cancel()
        blameTasks[doc.path] = Task { [weak self, weak doc] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, let self, let doc else { return }
            self.loadBlame(doc)
        }
    }

    /// Stores a blame result unless a newer request for the same file was made since. nil (not tracked, not in a
    /// repository) clears it.
    func applyBlameResult(path: String, generation: Int, lines: [BlameLine]?, lineCount: Int? = nil) {
        guard blameGeneration[path] == generation else { return }
        blameStale.remove(path)
        blameLineCount[path] = lineCount
        if let lines {
            var map: [Int: BlameLine] = [:]
            for l in lines { map[l.line] = l }
            blameCache[path] = map
        } else {
            blameCache[path] = nil
        }
        for ctx in contexts.values { for d in ctx.documents where d.path == path { applyBlameAnnotations(d) } }
        if current.activeDocument?.path == path { updateBlame() }
    }

    func applyBlameAnnotations(_ doc: Document) {
        let lines = blameEnabled && settings.blameAnnotations ? blameCache[doc.path] : nil
        let stale = blameStale.contains(doc.path)
        let annotations = lines.map { stale ? [:] : BlameAnnotations.make(Array($0.values)) }
        doc.allEditors.forEach { $0.gutterAnnotations = annotations }
    }

    /// After a settings change: shows or hides every column, and blames files that have no result yet.
    func applyBlameAnnotationsToAllEditors() {
        for ctx in contexts.values {
            for d in ctx.documents {
                attachBlame(d)
                if blameEnabled, settings.blameAnnotations || settings.inlineBlame,
                   !d.checksPending, blameCache[d.path] == nil || d.isDirty || blameStale.contains(d.path) { loadBlame(d) }
            }
        }
        updateBlame()
    }

    func gutterMenu(for doc: Document, line: Int, onAnnotation: Bool) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let toggle = ClosureMenuItem("Annotate with Git Blame") { [weak self] in
            guard let self else { return }
            self.environment.update { $0.blameAnnotations.toggle() }
            self.applyBlameAnnotationsToAllEditors()
        }
        toggle.state = settings.blameAnnotations ? .on : .off
        toggle.isEnabled = blameEnabled && blameCache[doc.path] != nil
        menu.addItem(toggle)
        if onAnnotation, let b = blameCache[doc.path]?[line], !b.isUncommitted {
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem("Show Commit in Log") { [weak self, weak doc] in
                guard let self, let doc else { return }
                self.showBlameCommit(doc, line: line)
            })
            menu.addItem(ClosureMenuItem("Copy Revision Hash") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(b.fullSha, forType: .string)
            })
        }
        return menu
    }

    /// Opens the Git tool window's Log on the commit that last changed `line`, with this file selected.
    func showBlameCommit(_ doc: Document, line: Int) {
        guard blameEnabled, let b = blameCache[doc.path]?[line], !b.isUncommitted else { return }
        showTool(.git)
        let base = current.path
        let rel = doc.path.hasPrefix(base + "/") ? String(doc.path.dropFirst(base.count + 1)) : doc.path
        Task { await gitPanel?.showCommit(sha: b.fullSha, path: rel) }
    }

    private static let blameAge = RelativeDateTimeFormatter()   // the caret moves often

    func updateBlame() {
        guard blameEnabled, settings.inlineBlame, let d = current?.activeDocument, !blameStale.contains(d.path),
              let b = blameCache[d.path]?[d.editor.cursorPosition.line] else {
            statusBar.blame.stringValue = ""
            statusBar.blame.toolTip = nil
            return
        }
        if b.isUncommitted { statusBar.blame.stringValue = "Not committed yet"; statusBar.blame.toolTip = nil; return }
        let ago = Self.blameAge.localizedString(for: b.date, relativeTo: Date())
        statusBar.blame.stringValue = "\(b.author), \(ago) · \(b.summary.prefix(60))"
        statusBar.blame.toolTip = "\(b.sha) \(b.author) \(b.date)\n\(b.summary)"
    }
}
