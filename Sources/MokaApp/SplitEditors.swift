import AppKit
import MokaCore
import MokaEditor
import WebKit

/// The editor's panes: any number of them, side by side and stacked, each with its own tabs (`WorktreeContext.panes`).
extension ProjectWindowController {
    /// The tab strip and editor of a pane, made the first time the pane is shown.
    func editorArea(forPane pane: Int) -> EditorArea {
        if let area = editorAreas[pane] { return area }
        let area = EditorArea()
        area.pathRoot = current?.path
        editorAreas[pane] = area
        wireEditorArea(area, pane: pane)
        return area
    }

    /// Lets go of the areas whose pane was closed.
    func dropUnusedEditorAreas() {
        for (pane, area) in editorAreas where !current.panes.tree.contains(pane) {
            area.setOverlay(nil)
            area.show(documents: [], active: -1)
            editorAreas[pane] = nil
        }
    }

    /// Wires a pane's strip, or that of the editor beside a workspace tool (`pane` nil).
    func wireEditorArea(_ area: EditorArea, pane: Int?) {
        let documents: () -> [Document] = { [weak self] in
            guard let self, self.current != nil else { return [] }
            return pane.map { self.current.documents(inPane: $0) } ?? self.sideDocuments
        }
        let document: (Int) -> Document? = { i in
            let docs = documents()
            return docs.indices.contains(i) ? docs[i] : nil
        }
        area.onSelect = { [weak self] i in
            guard let self else { return }
            self.closeGitDiff()
            guard let d = document(i), let g = self.current.documents.firstIndex(where: { $0 === d }) else { return }
            self.activateTab(g, inPane: pane)
            self.syncReviewCompare()
        }
        area.onClose = { [weak self] i in if let d = document(i) { self?.close([d], inPane: pane) } }
        area.onCloseOthers = { [weak self] i in
            guard let keep = document(i) else { return }
            self?.close(documents().filter { $0 !== keep }, inPane: pane)
        }
        area.onCloseAll = { [weak self] in self?.close(documents(), inPane: pane) }
        area.onReveal = { [weak self] i in if let d = document(i) { self?.fileTree.reveal(path: d.path) } }
        guard let pane else { return }
        area.pane = pane
        area.onSplit = { [weak self] i, edge, move in
            guard let self, let d = document(i) else { return }
            self.closeGitDiff()
            self.split(d, from: pane, at: edge, move: move)
        }
        area.onMoveToNextSplit = { [weak self] i in if let d = document(i) { self?.moveToNextSplit(d, from: pane) } }
        area.isSplit = { [weak self] in self?.current?.panes.tree.isSplit == true }
        area.onDropTab = { [weak self] tab, target in self?.drop(tab, on: target, ofPane: pane) ?? false }
    }

    // MARK: Views

    /// Gives every pane a view of each of its files: the file's own editor in one of them, further views on the same
    /// text in the others.
    func syncEditorViews() {
        for d in current.documents {
            let holders = current.panes.panes(showing: d.path)
            guard let first = holders.first else { continue }
            if !holders.contains(d.homePane) {
                // The pane with the file's own editor is gone: it takes the place of another view, where that one was.
                let pane = holders.contains(current.panes.focused) ? current.panes.focused : first
                if let view = d.clones.removeValue(forKey: pane) {
                    d.editor.takePlace(of: view)
                    view.detach()
                }
                d.homePane = pane
            }
            for (pane, view) in d.clones where !holders.contains(pane) || pane == d.homePane {
                view.detach()
                d.clones[pane] = nil
            }
            for pane in holders where pane != d.homePane && d.clones[pane] == nil { addView(of: d, inPane: pane) }
        }
    }

    private func addView(of d: Document, inPane pane: Int) {
        let view = CodeEditorView(cloneOf: d.editor)
        view.delegate = self
        view.breakpointLines = d.editor.breakpointLines
        view.setDiagnostics(d.diagnostics)
        view.onBreakpointToggle = { [weak d, weak view] line in
            guard let d, let view else { return }
            d.allEditors.forEach { if $0 !== view { $0.breakpointLines = view.breakpointLines } }
            d.editor.onBreakpointToggle?(line)
        }
        d.clones[pane] = view
        attachBlame(d)
        refreshLineChanges(d)
    }

    /// The strip of the pane the user works in shows it; with one pane there is nothing to tell apart.
    func showFocusedPane() {
        for (pane, area) in editorAreas { area.isPaneFocused = !current.panes.tree.isSplit || pane == current.panes.focused }
    }

    /// Called when focus lands in an editor: its file and pane become the active ones.
    func editorGainedFocus(_ editor: CodeEditorView) {
        guard let i = current.documents.firstIndex(where: { $0.pane(of: editor) != nil }),
              let pane = current.documents[i].pane(of: editor), !current.documents[i].isCatchingUp else { return }
        guard i != current.activeIndex || current.panes.focused != pane else { return }
        current.activeIndex = i
        current.panes.select(current.documents[i].path, in: pane)
        showFocusedPane()
        updateWindowTitle()
        updateStatusBar()
        refreshStructure()
    }

    /// The editor view the user is working in.
    var focusedEditor: CodeEditorView? { current?.activeDocument?.view(inPane: current.panes.focused) }

    /// The one an editing command of the menu works on, when it can be seen.
    private var editorInSight: CodeEditorView? {
        let views = [focusedEditor].compactMap { $0 } + (current?.activeDocument?.allEditors ?? [])
        return views.first { $0.window != nil && !$0.isHiddenOrHasHiddenAncestor }
    }

    /// The user is writing in something that is not the editor: a prompt, a search field, the terminal.
    private var isTypingElsewhere: Bool {
        guard let place = window?.firstResponder, place is NSTextInputClient, (place as? NSTextView)?.isEditable != false,
              !(place is WKWebView) else { return false }   // the Markdown preview, only to be read
        return current?.activeDocument?.allEditors.contains { $0.textView === place } != true
    }

    /// Gives the focus to the editor in sight, so ⌘Z finds what a command does there. Not while the user types elsewhere.
    func focusEditorToEdit() -> CodeEditorView? {
        guard !isTypingElsewhere, let editor = editorInSight else { return nil }
        editor.focus()
        return editor
    }

    /// Runs an editing command of the menu. The menu takes its keys from whatever has the focus, so in another text they
    /// do what they mean in any text: `elsewhere`.
    func edit(elsewhere: Selector? = nil, _ command: (CodeEditorView) -> Void) {
        edit(elsewhere: elsewhere, keys: NSApp.keyWindow, command)
    }

    /// `keys` is the window the keys go to, which can also be Search Everywhere or a sheet.
    func edit(elsewhere: Selector? = nil, keys: NSWindow?, _ command: (CodeEditorView) -> Void) {
        let front = keys.flatMap { $0 !== window && $0.isVisible ? $0 : nil }
        if front == nil, let editor = focusEditorToEdit() { return command(editor) }
        if front != nil || isTypingElsewhere, let elsewhere, let text = (front ?? window)?.firstResponder as? NSTextView, text.isEditable {
            text.doCommand(by: elsewhere)
        } else {
            NSSound.beep()
        }
    }

    // MARK: Splitting

    @objc func openInOtherSplit(_ sender: Any?) { splitActiveEditor(at: .right, move: false) }
    @objc func openInSplitDown(_ sender: Any?) { splitActiveEditor(at: .bottom, move: false) }
    @objc func splitRight(_ sender: Any?) { splitActiveEditor(at: .right, move: true) }
    @objc func splitDown(_ sender: Any?) { splitActiveEditor(at: .bottom, move: true) }

    private func splitActiveEditor(at edge: PaneTree.Edge, move: Bool) {
        guard sideEditor == nil, let d = current.activeDocument else { return }
        split(d, from: current.panes.focused, at: edge, move: move)
    }

    /// Opens a pane beside `pane` with the file in it, at the place it was being read.
    func split(_ d: Document, from pane: Int, at edge: PaneTree.Edge, move: Bool) {
        guard editorSplit.hasRoom(toSplit: pane, at: edge) else { NSSound.beep(); return }
        let offset = d.view(inPane: pane).selectedRange.location
        guard let new = current.panes.split(pane, at: edge, with: d.path, move: move) else { return }
        showPanes(focusing: new, d, at: offset)
    }

    /// Shows the panes after a change to them, with the focus on `d` in `pane`.
    private func showPanes(focusing pane: Int, _ d: Document, at offset: Int? = nil) {
        current.activeIndex = current.documents.firstIndex { $0 === d } ?? current.activeIndex
        refreshEditorArea(preferredPane: pane)
        let view = d.view(inPane: pane)
        editorSplit.layoutSubtreeIfNeeded()
        if let offset { view.revealOffset(offset) }
        view.focus()
        resetHorizontalScroll(view)
        scheduleStateSave()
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
        guard current.panes.tree.isSplit, let d = current.activeDocument else { return }
        current.panes.unsplit()
        showPanes(focusing: current.panes.focused, d)
    }

    @objc func rotateSplit(_ sender: Any?) {
        guard current.panes.tree.isSplit, let d = current.activeDocument else { return }
        current.panes.rotateSplit()
        showPanes(focusing: current.panes.focused, d)
    }

    @objc func focusOtherSplit(_ sender: Any?) {
        guard let next = current.panes.tree.next(after: current.panes.focused), let path = current.panes.selected(in: next),
              let i = current.documents.firstIndex(where: { $0.path == path }) else { return }
        activateTab(i, inPane: next)
    }

    @objc func moveToOtherSplit(_ sender: Any?) {
        if let d = current.activeDocument { moveToNextSplit(d, from: current.panes.focused) }
    }

    private func moveToNextSplit(_ d: Document, from pane: Int) {
        guard let next = current.panes.tree.next(after: pane) else { return }
        current.panes.move(d.path, from: pane, to: next)
        showPanes(focusing: next, d)
    }

    /// The next or previous tab of the focused pane (of the editor beside a workspace tool, while that shows).
    func stepTab(_ step: Int) {
        let docs = sideEditor == nil ? current.documents(inPane: current.panes.focused) : sideDocuments
        guard docs.count > 1, let i = docs.firstIndex(where: { $0 === current.activeDocument }) else { return }
        let next = docs[(i + step + docs.count) % docs.count]
        if let g = current.documents.firstIndex(where: { $0 === next }) { activateTab(g, inPane: current.panes.focused) }
    }

    /// A tab dropped on `pane`: on its strip it goes to that place, in the middle it joins the pane, at an edge it opens
    /// a new one there. Holding ⌥ leaves the tab where it was too.
    private func drop(_ tab: DraggedTab, on target: EditorDropTarget, ofPane pane: Int) -> Bool {
        guard let d = current.document(for: tab.path), current.panes.tabs(in: tab.pane).contains(tab.path) else { return false }
        closeGitDiff()
        switch target {
        case .strip(let index):
            current.panes.move(tab.path, from: tab.pane, to: pane, at: index)
        case .center:
            guard pane != tab.pane else { return false }
            current.panes.move(tab.path, from: tab.pane, to: pane)
        case .edge(let edge):
            let move = !NSEvent.modifierFlags.contains(.option)
            // Its only tab dropped at its own edge: nothing would change.
            if move, pane == tab.pane, current.panes.tabs(in: pane).count == 1 { return false }
            guard editorSplit.hasRoom(toSplit: pane, at: edge) else { return false }
            let offset = d.view(inPane: tab.pane).selectedRange.location
            guard let new = current.panes.split(pane, at: edge, with: tab.path, move: false) else { return false }
            if move { current.panes.close(tab.path, in: tab.pane) }
            showPanes(focusing: new, d, at: offset)
            return true
        }
        showPanes(focusing: pane, d)
        return true
    }
}

private extension CodeEditorView {
    /// Takes over the caret and scroll position of another view on the same text.
    func takePlace(of other: CodeEditorView) {
        selectedRange = other.selectedRange
        guard let from = other.textView.enclosingScrollView?.contentView, let scroll = textView.enclosingScrollView else { return }
        scroll.contentView.scroll(to: from.bounds.origin)
        scroll.reflectScrolledClipView(scroll.contentView)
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
