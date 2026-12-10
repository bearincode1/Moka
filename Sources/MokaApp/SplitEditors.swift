import AppKit
import MokaCore
import MokaEditor

/// Two editor panes with a resizable divider.
extension ProjectWindowController {
    func wireEditorArea(_ area: EditorArea, pane: Int?) {
        func documents() -> [Document] { pane.map { current.documents(inPane: $0) } ?? sideDocuments }
        func global(_ i: Int) -> Int? {
            let docs = documents()
            guard docs.indices.contains(i) else { return nil }
            return current.documents.firstIndex { $0 === docs[i] }
        }
        area.onSelect = { [weak self] i in
            self?.closeGitDiff()
            if let g = global(i) {
                self?.activateTab(g, inPane: pane)
                self?.syncReviewCompare()
            }
        }
        area.onClose = { [weak self] i in
            guard let self, let g = global(i) else { return }
            let d = self.current.documents[g]
            if let pane, self.current.mirrored.contains(d.path) {
                self.removeMirror(d, keepPane: 1 - pane)
                self.refreshEditorArea()
            } else {
                self.closeTab(at: g)
            }
        }
        area.onCloseOthers = { [weak self] i in
            guard let self, let g = global(i) else { return }
            let keep = self.current.documents[g]
            let others = documents().filter { $0 !== keep }
            guard self.confirmClose(others) else { return }
            for d in others { if let idx = self.current.documents.firstIndex(where: { $0 === d }) { self.current.documents.remove(at: idx); self.documentClosed(d, in: self.current) } }
            self.current.activeIndex = self.current.documents.firstIndex { $0 === keep } ?? 0
            self.refreshEditorArea()
        }
        area.onCloseAll = { [weak self] in
            guard let self else { return }
            let docs = documents()
            guard self.confirmClose(docs) else { return }
            for d in docs { if let idx = self.current.documents.firstIndex(where: { $0 === d }) { self.current.documents.remove(at: idx); self.documentClosed(d, in: self.current) } }
            self.current.activeIndex = self.current.documents.isEmpty ? -1 : 0
            self.refreshEditorArea()
        }
        if let pane {
            area.onSplit = { [weak self] i, isVertical, move in
                guard let self, let g = global(i) else { return }
                self.closeGitDiff()
                self.activateTab(g, inPane: pane)
                if move {
                    self.moveActiveEditorToSplit(isVertical: isVertical)
                } else {
                    self.splitActiveEditor(isVertical: isVertical)
                }
            }
        }
        area.onReveal = { [weak self] i in
            guard let self, let g = global(i) else { return }
            self.fileTree.reveal(path: self.current.documents[g].path)
        }
    }

    /// Called when focus lands in an editor of the other pane: make its document the active one.
    func editorGainedFocus(_ editor: CodeEditorView) {
        guard let i = current.documents.firstIndex(where: { $0.editor === editor || $0.clone === editor }) else { return }
        let d = current.documents[i]
        // Which pane holds this particular view?
        let primaryPane = current.pane[d.path] ?? 0
        let paneOfView = (d.clone === editor) ? 1 - primaryPane : primaryPane
        guard i != current.activeIndex || current.focusedPane != paneOfView else { return }
        current.activeIndex = i
        current.focusedPane = paneOfView
        current.paneActive[paneOfView] = d.path
        updateWindowTitle()
        updateStatusBar()
        refreshStructure()
    }

    /// The editor view the user is working in (primary or clone, depending on the focused pane).
    var focusedEditor: CodeEditorView? {
        guard let d = current.activeDocument else { return nil }
        return current.view(of: d, inPane: current.focusedPane)
    }

    @objc func openInOtherSplit(_ sender: Any?) { splitActiveEditor(isVertical: true) }
    @objc func openInSplitDown(_ sender: Any?) { splitActiveEditor(isVertical: false) }

    /// Show the same text in both panes, each with its own selection and scroll position.
    private func splitActiveEditor(isVertical: Bool) {
        guard sideEditor == nil, let d = current.activeDocument else { return }
        let offset = focusedEditor?.selectedRange.location ?? d.editor.selectedRange.location
        current.splitIsVertical = isVertical
        if !current.mirrored.contains(d.path) {
            let clone = CodeEditorView(cloneOf: d.editor)
            clone.delegate = self
            clone.breakpointLines = d.editor.breakpointLines
            clone.setDiagnostics(d.diagnostics)
            clone.onBreakpointToggle = { [weak self, weak d, weak clone] line in
                guard let d, let clone else { return }
                d.editor.breakpointLines = clone.breakpointLines
                d.editor.onBreakpointToggle?(line)
                _ = self
            }
            d.clone = clone
            attachBlame(d)
            current.mirrored.insert(d.path)
            refreshLineChanges(d)
        }
        let other = 1 - current.focusedPane
        current.paneActive[other] = d.path
        current.focusedPane = other
        refreshEditorArea()
        let view = current.view(of: d, inPane: other)
        view.revealOffset(offset)
        view.focus()
    }

    /// Removes the mirror of a file; the remaining view stays in `keepPane`.
    func removeMirror(_ d: Document, keepPane: Int) {
        guard current.mirrored.contains(d.path) else { return }
        current.mirrored.remove(d.path)
        current.pane[d.path] = keepPane
        d.clone?.detach()
        d.clone = nil
        if current.paneActive[1 - keepPane] == d.path { current.paneActive[1 - keepPane] = nil }
    }

    @objc func splitRight(_ sender: Any?) { moveActiveEditorToSplit(isVertical: true) }
    @objc func splitDown(_ sender: Any?) { moveActiveEditorToSplit(isVertical: false) }

    private func moveActiveEditorToSplit(isVertical: Bool) {
        guard sideEditor == nil, let d = current.activeDocument else { return }
        current.splitIsVertical = isVertical
        let source = current.focusedPane
        let target = 1 - source
        if current.mirrored.contains(d.path) { removeMirror(d, keepPane: target) }
        current.pane[d.path] = target
        // The pane being left shows its next file.
        current.paneActive[source] = current.documents(inPane: source).first?.path
        current.focusedPane = target
        refreshEditorArea()
        d.editor.focus()
        resetHorizontalScroll(d.editor)
    }

    /// After a pane resize the editor may keep a stale horizontal offset; snap back to column 0.
    func resetHorizontalScroll(_ editor: CodeEditorView) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            guard let clip = editor.textView.enclosingScrollView?.contentView else { return }
            clip.scroll(to: NSPoint(x: 0, y: clip.bounds.origin.y))
            editor.textView.enclosingScrollView?.reflectScrolledClipView(clip)
        }
    }

    @objc func unsplit(_ sender: Any?) {
        for d in current.documents where current.mirrored.contains(d.path) { removeMirror(d, keepPane: 0) }
        for d in current.documents { current.pane[d.path] = 0 }
        current.focusedPane = 0
        refreshEditorArea()
        current.activeDocument?.editor.focus()
        for d in current.documents { resetHorizontalScroll(d.editor) }
    }

    @objc func focusOtherSplit(_ sender: Any?) {
        let other = 1 - current.focusedPane
        guard let path = current.paneActive[other] ?? current.documents(inPane: other).first?.path,
              let i = current.documents.firstIndex(where: { $0.path == path }) else { return }
        activateTab(i, inPane: other)
    }
}

// MARK: - Folding & multiple carets (menu entries; the editor also handles the keys itself)
extension ProjectWindowController {
    @objc func foldAtCaret(_ sender: Any?) { focusedEditor?.toggleFoldAtCaret() }
    @objc func foldAllRegions(_ sender: Any?) { focusedEditor?.foldAll() }
    @objc func unfoldAllRegions(_ sender: Any?) { focusedEditor?.unfoldAll() }
    @objc func addNextOccurrence(_ sender: Any?) { focusedEditor?.selectNextOccurrence() }
    @objc func selectAllOccurrencesAction(_ sender: Any?) { focusedEditor?.selectAllOccurrences() }
}
