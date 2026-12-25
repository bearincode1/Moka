import AppKit
import MokaCore
import MokaEditor
import MokaLSP
import MokaIndex
import MokaGit
import MokaDatabase

/// `TextRange` also exists in CoreServices; pin the app to MokaCore's.
typealias TextRange = MokaCore.TextRange

// MARK: - Document lifecycle → language servers, git gutter, lint

extension ProjectWindowController {
    func wireLanguageServers(_ ctx: WorktreeContext) {
        ctx.lsp.onDiagnostics = { [weak self, weak ctx] path, diags in
            guard let self, let ctx, let doc = ctx.document(for: path) else { return }
            doc.serverDiagnostics = diags
            doc.mergeDiagnostics()
            if ctx === self.current { self.updateStatusBar(); if self.activeTool == .problems { self.refreshProblemsPanel() } }
        }
        ctx.lsp.onStatusChange = { [weak self, weak ctx] language, status in
            // A server that went (crashed, changed in Settings) took its open files with it: the next one is told of them.
            switch status {
            case .stopped, .failed, .notInstalled: ctx?.documents.forEach { if $0.language == language { $0.lspOpened = false } }
            case .starting, .running: break
            }
            self?.updateStatusBar()
        }
    }

    func documentOpened(_ doc: Document, in ctx: WorktreeContext) {
        doc.editor.contextMenuExtender = { [weak self, weak doc] menu in
            self?.extendEditorMenu(menu)
            guard let self, let doc, self.repository != nil else { return }
            menu.addItem(ClosureMenuItem("Show File History") { [weak self, weak doc] in if let doc { self?.showHistory(ofFile: doc.path) } })
        }
        attachBreakpoints(doc)
        attachBlame(doc)
        Task { await self.lspOpen(doc, in: ctx) }
    }

    /// The files on screen: the selected tab of each pane, and the active one.
    var shownDocuments: [Document] {
        guard let current else { return [] }
        let paths = Set(current.panes.tree.panes.compactMap { current.panes.selected(in: $0) })
        return current.documents.filter { paths.contains($0.path) || $0 === current.activeDocument }
    }

    /// Runs, for the files on screen, the checks that were left for when they are shown.
    func checkShownDocuments() {
        for doc in shownDocuments {
            if doc.checksPending {
                doc.checksPending = false
                doc.lineChangesPending = false
                loadBlame(doc)
                refreshLineChanges(doc)
                scheduleLint(doc)
                runStaticAnalysis(doc)
            } else if doc.lineChangesPending {
                doc.lineChangesPending = false
                refreshLineChanges(doc)
            }
        }
    }

    /// HEAD moved: gutters compare with the new one, at once for the files on screen.
    func reloadLineChanges() {
        for d in current.documents { d.headLoaded = false; d.lineChangesPending = true }
        checkShownDocuments()
    }

    func lspOpen(_ doc: Document, in ctx: WorktreeContext) async {
        // Asked again after the wait: two callers may have waited for the same server, and the file may have been closed.
        guard !doc.lspOpened, let client = await ctx.lsp.client(for: doc.language), !doc.lspOpened,
              ctx.documents.contains(where: { $0 === doc }) else { updateStatusBar(); return }
        doc.lspOpened = true
        await client.didOpen(path: doc.path, language: doc.language, text: doc.text)
        updateStatusBar()
    }

    func documentClosed(_ doc: Document, in ctx: WorktreeContext) {
        changeTasks[doc.path]?.cancel()
        lintTasks[doc.path]?.cancel()
        guard doc.lspOpened else { return }
        doc.lspOpened = false
        let path = doc.path   // it may have another one by then
        Task { if let c = await ctx.lsp.client(for: doc.language) { await c.didClose(path: path) } }
    }

    func documentSaved(_ doc: Document) {
        let ctx = contexts.values.first { $0.documents.contains { $0 === doc } } ?? current!
        let text = doc.text
        Task {
            if doc.lspOpened, let c = await ctx.lsp.client(for: doc.language) { await c.didSave(path: doc.path, text: text) }
            if doc.language == .php, let index = ctx.index { await index.update(path: doc.path, text: text) }
        }
        ctx.navigator?.refresh(changed: [doc.path])
        if doc.name == EditorConfig.fileName { editorConfigChanged() }
        refreshLineChanges(doc)
        scheduleLint(doc, delay: 0)
        runStaticAnalysis(doc)
        refreshGitStatus(debounce: 0.3)
        loadBlame(doc)
    }

    func documentReloaded(_ doc: Document) {
        documentTextChanged(doc)
        doc.markdownView?.refresh()
    }

    func documentTextChanged(_ doc: Document) {
        let ctx = contexts.values.first { $0.documents.contains { $0 === doc } } ?? current!
        changeTasks[doc.path]?.cancel()
        changeTasks[doc.path] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled, let self else { return }
            if doc.lspOpened, let c = await ctx.lsp.client(for: doc.language) {
                await c.didChange(path: doc.path, text: doc.text)
            } else {
                await self.lspOpen(doc, in: ctx)
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            self.refreshLineChanges(doc)
        }
        scheduleLint(doc)
        blameTextChanged(doc)
    }

    // MARK: Git gutter

    func refreshLineChanges(_ doc: Document) {
        guard settings.isEnabled(.gitIntegration), let repo = repository else { return }
        Task {
            if !doc.headLoaded {
                doc.headContent = await repo.headContent(of: doc.path)
                doc.headLoaded = true
            }
            let head = doc.reviewBaseContent ?? doc.headContent
            let text = doc.text
            let changes = await Task.detached(priority: .utility) { GitRepository.lineChanges(old: head, new: text) }.value
            doc.allEditors.forEach { $0.setLineChanges(changes) }
        }
    }

    // MARK: php -l (works without any language server)

    func scheduleLint(_ doc: Document, delay: Double = 0.8) {
        guard doc.language == .php, settings.isEnabled(.diagnostics) else { return }
        lintTasks[doc.path]?.cancel()
        lintTasks[doc.path] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
            guard !Task.isCancelled, Shell.which("php") != nil else { return }
            let text = doc.text
            guard let r = try? await Shell.run("php", ["-l", "-d", "display_errors=stderr", "-d", "error_reporting=E_ALL"], stdin: text, stopsOnCancel: true),
                  !Task.isCancelled else { return }
            doc.lintDiagnostics = PHPLint.parse(r.stdout + "\n" + r.stderr, text: text)
            doc.mergeDiagnostics()
            if let self, doc === self.current.activeDocument { self.updateStatusBar() }
        }
    }

    // MARK: Indexing

    func startIndexing(_ ctx: WorktreeContext, force: Bool = false) {
        guard let index = ctx.index else { return }
        ctx.indexReady = false
        ctx.indexProgress = (0, 0)
        Task { [weak self, weak ctx] in
            await index.build { done, total in
                Task { @MainActor in
                    guard let ctx else { return }
                    ctx.indexProgress = (done, total)
                    if ctx === self?.current, done % 200 == 0 || done == total { self?.updateStatusBar() }
                }
            }
            guard let ctx else { return }
            ctx.indexReady = true
            if ctx === self?.current { self?.updateStatusBar() }
        }
    }

    // MARK: Problems tool window

    func refreshProblemsPanel() {
        var lines: [ResultLine] = []
        for d in current.documents {
            for diag in d.diagnostics.sorted(by: { $0.range.start < $1.range.start }) {
                let mark = diag.severity == .error ? UI.Status.danger : (diag.severity == .warning ? UI.Status.warning : UI.Status.info)
                lines.append(ResultLine(path: d.path, line: diag.range.start.line, column: diag.range.start.character, length: 0,
                                        text: "\(diag.message)\(diag.source.map { "  [\($0)]" } ?? "")", mark: mark))
            }
        }
        problemsPanel.show(title: lines.isEmpty ? "" : ResultsPanel.count(lines.count, "problem") + " in open files",
                           root: current.path, results: lines, empty: "No problems in the open files")
    }
}

// MARK: - CodeEditorDelegate

extension ProjectWindowController: @MainActor CodeEditorDelegate {
    func document(for editor: CodeEditorView) -> (Document, WorktreeContext)? {
        for ctx in contexts.values {
            if let d = ctx.documents.first(where: { $0.pane(of: editor) != nil }) { return (d, ctx) }
        }
        return nil
    }

    func editorTextDidChange(_ editor: CodeEditorView) {
        guard let (doc, _) = document(for: editor) else { return }
        doc.markDirty()
        documentTextChanged(doc)
        doc.markdownView?.refresh()
        scheduleIdleSave(doc)
        conflictTextChanged(doc)
    }

    func editorWillJump(_ editor: CodeEditorView) { if editor === focusedEditor { pushHistory() } }

    func editorVimStatusChanged(_ editor: CodeEditorView) { if editor === focusedEditor { updateVimStatus() } }

    func updateVimStatus() {
        statusBar.vim.stringValue = focusedEditor?.vimStatus ?? ""
        statusBar.vim.isHidden = statusBar.vim.stringValue.isEmpty
    }

    func editorSelectionDidChange(_ editor: CodeEditorView) {
        editorGainedFocus(editor)
        if let (doc, _) = document(for: editor) { conflictTextChanged(doc) }   // the bar names the conflict at the caret
        if editor === current.activeDocument?.editor {
            let pos = editor.cursorPosition
            statusBar.position.stringValue = "\(pos.line + 1):\(pos.character + 1)"
            updateBlame()
            scheduleAgentSuggestions()
        }
    }

    func editor(_ editor: CodeEditorView, completionsAt offset: Int, explicit: Bool, completion: @escaping ([CompletionItem]) -> Void) {
        guard let (doc, ctx) = document(for: editor) else { completion([]); return }
        let text = doc.text
        let path = doc.path, language = doc.language
        let pos = text.position(ofUTF16Offset: offset)
        Task {
            // 1. Framework strings: route('…'), config('…'), view('…'), twig templates … (may read the project's files)
            if let nav = ctx.navigator, [.php, .blade, .twig, .yaml].contains(language) {
                let items = await Task.detached(priority: .userInitiated) {
                    nav.completions(in: text, path: path, language: language, offset: offset)
                }.value
                if !items.isEmpty { completion(items); return }
            }
            // 1b. Eloquent / Doctrine model members ($user->email, User::where, scopes, relations)
            if doc.language == .php, let nav = ctx.navigator, let index = ctx.index {
                let items = await nav.modelCompletions(in: text, path: path, offset: offset, index: index)
                if !items.isEmpty {
                    // Merge with the language server's members so real methods are still offered.
                    var merged = items
                    if let client = await ctx.lsp.client(for: doc.language) {
                        if doc.lspOpened { await client.didChange(path: path, text: text) } else { await self.lspOpen(doc, in: ctx) }
                        let names = Set(items.map(\.label))
                        merged += ((try? await client.completion(path: path, position: pos)) ?? []).filter { !names.contains($0.label) }
                    }
                    completion(merged); return
                }
            }
            // 2. Language server
            if let client = await ctx.lsp.client(for: doc.language) {
                if doc.lspOpened { await client.didChange(path: path, text: text) } else { await self.lspOpen(doc, in: ctx) }
                if let items = try? await client.completion(path: path, position: pos), !items.isEmpty {
                    completion(items); return
                }
            }
            // 3. Fallback: project index + words in this file
            completion(await self.fallbackCompletions(text: text, offset: offset, ctx: ctx, language: doc.language))
        }
    }

    func editor(_ editor: CodeEditorView, resolve item: CompletionItem, completion: @escaping (CompletionItem) -> Void) {
        guard let (doc, ctx) = document(for: editor) else { return }
        Task {
            guard let client = await ctx.lsp.client(for: doc.language), let whole = try? await client.resolveCompletion(item) else { return }
            doc.catchUp { completion(whole) }   // the user may be in another file by now
        }
    }

    func editor(_ editor: CodeEditorView, signatureHelpAt offset: Int, completion: @escaping (SignatureHelp?) -> Void) {
        guard let (doc, ctx) = document(for: editor) else { completion(nil); return }
        let text = doc.text, path = doc.path
        let pos = text.position(ofUTF16Offset: offset)
        Task {
            guard let client = await ctx.lsp.client(for: doc.language) else { completion(nil); return }
            if doc.lspOpened { await client.didChange(path: path, text: text) } else { await self.lspOpen(doc, in: ctx) }
            completion(try? await client.signatureHelp(path: path, position: pos))
        }
    }

    func editor(_ editor: CodeEditorView, goToDefinitionAt offset: Int) {
        guard let (doc, ctx) = document(for: editor) else { return }
        let text = doc.text
        Task {
            var results: [SourceLocation] = []
            if let nav = ctx.navigator, [.php, .blade, .twig, .yaml].contains(doc.language) {
                let path = doc.path, language = doc.language
                results = await Task.detached(priority: .userInitiated) {
                    nav.definitions(in: text, path: path, language: language, offset: offset)
                }.value
            }
            if results.isEmpty, doc.language == .php, let nav = ctx.navigator, let index = ctx.index {
                results = await nav.modelDefinitions(in: text, path: doc.path, offset: offset, index: index)
            }
            if results.isEmpty, let client = await ctx.lsp.client(for: doc.language) {
                if doc.lspOpened { await client.didChange(path: doc.path, text: text) } else { await self.lspOpen(doc, in: ctx) }
                results = (try? await client.definition(path: doc.path, position: text.position(ofUTF16Offset: offset))) ?? []
            }
            if results.isEmpty, doc.language == .php, let index = ctx.index {
                results = await index.definition(in: text, path: doc.path, offset: offset)
            }
            self.navigate(to: results, title: "Choose Declaration", fallbackWord: Self.word(in: text, at: offset))
        }
    }

    func editor(_ editor: CodeEditorView, hoverAt offset: Int, completion: @escaping (String?) -> Void) {
        guard let (doc, ctx) = document(for: editor) else { completion(nil); return }
        Task {
            guard doc.lspOpened, let client = await ctx.lsp.client(for: doc.language) else { completion(nil); return }
            let h = try? await client.hover(path: doc.path, position: doc.text.position(ofUTF16Offset: offset))
            completion(h ?? nil)
        }
    }

    // MARK: Helpers

    func navigate(to results: [SourceLocation], title: String, fallbackWord: String?) {
        if results.count == 1 {
            let r = results[0]
            openFile(r.path, line: r.range.start.line, column: r.range.start.character)
        } else if results.count > 1 {
            palette.showList(over: window, title: title, items: results.map { r in
                PaletteItem(title: "\((r.path as NSString).lastPathComponent):\(r.range.start.line + 1)",
                            subtitle: r.preview ?? relativePath(r.path), icon: "arrow.right.circle") { [weak self] in
                    self?.openFile(r.path, line: r.range.start.line, column: r.range.start.character)
                }
            })
        } else if let w = fallbackWord, !w.isEmpty {
            NSSound.beep()
            statusBar.progress.stringValue = "No declaration found for “\(w)”"
        }
    }

    static func word(in text: String, at offset: Int) -> String? {
        let ns = text as NSString
        guard offset <= ns.length else { return nil }
        let isWord: (unichar) -> Bool = { c in
            (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36 || c == 92 || c > 127
        }
        var s = offset, e = offset
        while s > 0, isWord(ns.character(at: s - 1)) { s -= 1 }
        while e < ns.length, isWord(ns.character(at: e)) { e += 1 }
        return e > s ? ns.substring(with: NSRange(location: s, length: e - s)) : nil
    }

    /// The words of `text` longer than `prefix` that start with it, whatever the case; in the order they appear.
    nonisolated static func words(in text: String, startingWith prefix: String) -> [String] {
        func isWord(_ c: UInt16) -> Bool {
            if c < 128 { return (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36 }
            guard let s = Unicode.Scalar(c) else { return true }   // half of a pair: a letter outside the basic plane
            return s.properties.isAlphabetic || s.properties.numericType != nil
        }
        func lowered(_ c: UInt16) -> UInt16 { c >= 65 && c <= 90 ? c + 32 : c }
        let u = Array(text.utf16), p = prefix.utf16.map(lowered)
        var out: [String] = [], seen = Set<String>()
        var i = 0
        while i < u.count {
            guard isWord(u[i]) else { i += 1; continue }
            let start = i
            while i < u.count, isWord(u[i]) { i += 1 }
            guard i - start > p.count, p.indices.allSatisfy({ lowered(u[start + $0]) == p[$0] }) else { continue }
            let word = String(decoding: u[start..<i], as: UTF16.self)
            if seen.insert(word).inserted { out.append(word) }
        }
        return out
    }

    func fallbackCompletions(text: String, offset: Int, ctx: WorktreeContext, language: Language) async -> [CompletionItem] {
        let ns = text as NSString
        var s = offset
        while s > 0 {
            let c = ns.character(at: s - 1)
            if (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36 { s -= 1 } else { break }
        }
        let prefix = ns.substring(with: NSRange(location: s, length: offset - s))
        guard !prefix.isEmpty else { return [] }
        var items: [CompletionItem] = []
        var seen = Set<String>()
        if language == .php, let index = ctx.index, !prefix.hasPrefix("$") {
            for sym in await index.search(prefix, kinds: nil, limit: 40) where !seen.contains(sym.name) {
                seen.insert(sym.name)
                let kind: CompletionKind = {
                    switch sym.kind {
                    case .class, .enum: return .class
                    case .interface, .trait: return .interface
                    case .method: return .method
                    case .function: return .function
                    case .property: return .property
                    case .constant: return .constant
                    default: return .other
                    }
                }()
                items.append(CompletionItem(label: sym.name, detail: sym.qualifiedName, kind: kind))
            }
        }
        // Words already in the buffer (cheap and surprisingly useful).
        let words = await Task.detached(priority: .userInitiated) { Self.words(in: text, startingWith: prefix) }.value
        for w in words where !seen.contains(w) {
            items.append(CompletionItem(label: w, kind: w.hasPrefix("$") ? .variable : .text, sortText: "z" + w))
            if items.count > 80 { break }
        }
        return items
    }
}

// MARK: - Navigation commands

extension ProjectWindowController {
    @objc func goToDefinition(_ sender: Any?) {
        guard let d = current.activeDocument else { return }
        editor(d.editor, goToDefinitionAt: d.editor.selectedRange.location)
    }

    @objc func findUsages(_ sender: Any?) {
        guard let doc = current.activeDocument else { return }
        let ctx = current!
        let offset = doc.editor.selectedRange.location
        let text = doc.text
        let word = Self.word(in: text, at: offset) ?? ""
        Task {
            var locs: [SourceLocation] = []
            if let client = await ctx.lsp.client(for: doc.language) {
                if !doc.lspOpened { await self.lspOpen(doc, in: ctx) }
                locs = (try? await client.references(path: doc.path, position: text.position(ofUTF16Offset: offset))) ?? []
            }
            var results: [ResultLine]
            if !locs.isEmpty {
                results = locs.map { l in
                    let lineText = Self.line(l.range.start.line, ofFile: l.path, openDocs: ctx.documents)
                    return ResultLine(path: l.path, line: l.range.start.line, column: l.range.start.character,
                                      length: max(0, l.range.end.line == l.range.start.line ? l.range.end.character - l.range.start.character : 0),
                                      text: lineText)
                }
            } else {
                // Text-based fallback: whole-word search.
                let bare = word.hasPrefix("$") ? String(word.dropFirst()) : word
                guard !bare.isEmpty else { return }
                let escaped = NSRegularExpression.escapedPattern(for: bare)
                results = await ProjectSearch.run(query: "\\b\(escaped)\\b", root: ctx.path, caseSensitive: true, regex: true,
                                                  excluded: self.settings.excludedFolders + self.projectSettings.excludedFolders + ["vendor"]).lines
            }
            self.setBottomTool(.find)
            self.showList(title: "Usages of \(word)  ·  \(results.count)\(locs.isEmpty ? " (text search)" : "")", root: ctx.path, results: results, empty: "No usages of “\(word)”")
        }
    }

    @objc func goToImplementation(_ sender: Any?) {
        guard let doc = current.activeDocument else { return }
        let ctx = current!
        let offset = doc.editor.selectedRange.location
        Task {
            guard let client = await ctx.lsp.client(for: doc.language) else { NSSound.beep(); return }
            let locs = (try? await client.implementation(path: doc.path, position: doc.text.position(ofUTF16Offset: offset))) ?? []
            self.navigate(to: locs, title: "Choose Implementation", fallbackWord: Self.word(in: doc.text, at: offset))
        }
    }

    static func line(_ n: Int, ofFile path: String, openDocs: [Document]) -> String {
        let text = openDocs.first(where: { $0.path == path })?.text ?? Document.read(path) ?? ""
        var i = 0
        for l in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if i == n { return String(l) }
            i += 1
        }
        return ""
    }

    @objc func quickOpenFile(_ sender: Any?) {
        let ctx = current!
        let excluded = settings.excludedFolders + projectSettings.excludedFolders
        let recent = ctx.documents.map(\.path).reversed()
        palette.show(over: window, title: "Go to File", placeholder: "File name (e.g. UserCon, ctrl/user, .env)") { [weak self] q in
            guard let self else { return [] }
            let files = await ctx.fileList(excluded: excluded)
            return await Self.rankedFiles(q, files: files, recent: Array(recent), root: ctx.path).map { rel in
                PaletteItem(title: (rel as NSString).lastPathComponent, subtitle: (rel as NSString).deletingLastPathComponent, icon: "doc") {
                    self.openFile(ctx.path + "/" + rel)
                }
            }
        }
    }

    /// `rankFiles` off the main thread; the next keystroke cancels it.
    static func rankedFiles(_ q: String, files: Set<String>, recent: [String], root: String) async -> [String] {
        let work = Task.detached(priority: .userInitiated) { rankFiles(q, files: files, recent: recent, root: root) }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    nonisolated static func rankFiles(_ q: String, files: some Sequence<String>, recent: [String], root: String) -> [String] {
        if q.isEmpty { return recent.map { $0.hasPrefix(root + "/") ? String($0.dropFirst(root.count + 1)) : $0 } }
        let query = Fuzzy.Query(q.replacingOccurrences(of: " ", with: ""))
        var scored: [(path: String, score: Int)] = []
        scored.reserveCapacity(256)
        for (i, f) in files.enumerated() {
            if i % 1024 == 0, Task.isCancelled { return [] }
            guard var score = query.scoreFile(f) else { continue }
            if f.hasPrefix("vendor/") || f.hasPrefix("node_modules/") { score -= 200 }
            scored.append((f, score))
        }
        // Best first, then the shortest; the path itself settles the rest, so equal files never swap places.
        return scored.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            let a = $0.path.utf8.count, b = $1.path.utf8.count
            return a != b ? a < b : $0.path < $1.path
        }.prefix(100).map(\.path)
    }

    @objc func quickOpenClass(_ sender: Any?) { symbolPalette(title: "Go to Class", kinds: [.class, .interface, .trait, .enum]) }
    @objc func quickOpenSymbol(_ sender: Any?) { symbolPalette(title: "Go to Symbol", kinds: nil) }

    func symbolPalette(title: String, kinds: Set<SymbolInfo.Kind>?) {
        let ctx = current!
        palette.show(over: window, title: title, placeholder: kinds == nil ? "Symbol (e.g. save, User::find)" : "Class name (e.g. UsrCtrl, App\\Models\\User)") { [weak self] q in
            guard let self, !q.isEmpty else { return [] }
            var syms: [SymbolInfo] = []
            if let index = ctx.index { syms = await index.search(q, kinds: kinds, limit: 100) }
            if syms.isEmpty, let d = ctx.activeDocument, let client = await ctx.lsp.client(for: d.language) {
                syms = (try? await client.workspaceSymbols(query: q)) ?? []
            }
            return syms.map { s in self.paletteItem(for: s) }
        }
    }

    func paletteItem(for s: SymbolInfo) -> PaletteItem {
        let icon: String = {
            switch s.kind {
            case .class: return "c.circle"
            case .interface: return "i.circle"
            case .trait: return "t.circle"
            case .enum: return "e.circle"
            case .method, .function: return "f.circle"
            case .property: return "p.circle"
            case .constant: return "k.circle"
            default: return "circle"
            }
        }()
        return PaletteItem(title: s.name, subtitle: "\(s.qualifiedName)  ·  \(relativePath(s.location.path))", icon: icon) { [weak self] in
            self?.openFile(s.location.path, line: s.location.range.start.line, column: s.location.range.start.character)
        }
    }

    @objc func searchEverywhere(_ sender: Any?) {
        let ctx = current!
        let excluded = settings.excludedFolders + projectSettings.excludedFolders
        let recent = ctx.documents.map(\.path).reversed()
        let consoleSources = [
            ConsoleSearch.Source(store: projectDatabaseStore) { [weak self] f in
                guard let self else { return }
                self.showTool(.database)
                self.databasePanel?.openConsoleFile(f)
            },
            ConsoleSearch.Source(store: AppDelegate.globalDatabaseStore) { f in
                AppDelegate.showGlobalDatabaseWindow().openConsole(f)
            },
        ]
        palette.show(over: window, title: "Search Everywhere — files, classes, symbols, actions", placeholder: "Type to search") { [weak self] q in
            guard let self else { return [] }
            var items: [PaletteItem] = []
            let files = await ctx.fileList(excluded: excluded)
            items += await Self.rankedFiles(q, files: files, recent: Array(recent), root: ctx.path).prefix(q.isEmpty ? 30 : 12).map { rel in
                PaletteItem(title: (rel as NSString).lastPathComponent, subtitle: (rel as NSString).deletingLastPathComponent, icon: "doc") {
                    self.openFile(ctx.path + "/" + rel)
                }
            }
            items += await ConsoleSearch.items(q, sources: consoleSources, limit: q.isEmpty ? 5 : 8)
            if !q.isEmpty {
                if let index = ctx.index {
                    items += await index.search(q, kinds: nil, limit: 15).map { self.paletteItem(for: $0) }
                }
                items += self.actionItems(matching: q)
            }
            return items
        }
    }

    /// Menu actions searchable from Search Everywhere.
    func actionItems(matching q: String) -> [PaletteItem] {
        var out: [PaletteItem] = []
        func walk(_ menu: NSMenu, _ path: String) {
            for item in menu.items {
                if let sub = item.submenu { walk(sub, path.isEmpty ? item.title : path + " › " + item.title); continue }
                guard let action = item.action, !item.title.isEmpty, Fuzzy.score(q, item.title) != nil else { continue }
                out.append(PaletteItem(title: item.title, subtitle: "Action · \(path)", icon: "bolt") {
                    NSApp.sendAction(action, to: item.target, from: item)
                })
            }
        }
        if let main = NSApp.mainMenu { walk(main, "") }
        return Array(out.prefix(8))
    }

    @objc func fileStructure(_ sender: Any?) {
        guard let doc = current.activeDocument else { return }
        let ctx = current!
        Task { [self] in
            var syms: [SymbolInfo] = []
            if let client = await ctx.lsp.client(for: doc.language) {
                if !doc.lspOpened { await self.lspOpen(doc, in: ctx) }
                syms = (try? await client.documentSymbols(path: doc.path)) ?? []
            }
            if syms.isEmpty, doc.language == .php {
                syms = PHPSymbolExtractor.extract(source: doc.text, path: doc.path).symbolInfos(path: doc.path)
            }
            self.palette.showList(over: self.window, title: "File Structure — \(doc.name)", items: syms.map { s in
                PaletteItem(title: s.name, subtitle: "\(s.kind.rawValue)  ·  line \(s.location.range.start.line + 1)", icon: "list.bullet") {
                    [weak self] in self?.openFile(doc.path, line: s.location.range.start.line, column: s.location.range.start.character)
                }
            })
        }
    }
}

// MARK: - php -l output parsing

enum PHPLint {
    /// Parses "PHP Parse error:  syntax error, unexpected ... in Standard input code on line 12".
    static func parse(_ output: String, text: String) -> [Diagnostic] {
        var result: [Diagnostic] = []
        for raw in output.split(separator: "\n") {
            let line = String(raw)
            guard line.contains(" on line "), line.contains("error") || line.contains("Deprecated") || line.contains("Warning") else { continue }
            guard let r = line.range(of: " on line ", options: .backwards),
                  let n = Int(line[r.upperBound...].trimmingCharacters(in: .whitespaces)) else { continue }
            var msg = String(line[..<r.lowerBound])
            for p in ["PHP Parse error:", "PHP Fatal error:", "Parse error:", "Fatal error:", "PHP Deprecated:", "PHP Warning:"] {
                if msg.hasPrefix(p) { msg = String(msg.dropFirst(p.count)) }
            }
            if let inR = msg.range(of: " in Standard input code", options: .backwards) { msg = String(msg[..<inR.lowerBound]) }
            msg = msg.trimmingCharacters(in: .whitespaces)
            let lineIdx = max(0, n - 1)
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            let len = lines.indices.contains(lineIdx) ? (String(lines[lineIdx]) as NSString).length : 0
            let indent = lines.indices.contains(lineIdx) ? lines[lineIdx].prefix(while: { $0 == " " || $0 == "\t" }).count : 0
            let sev: DiagnosticSeverity = line.contains("error") ? .error : .warning
            result.append(Diagnostic(range: TextRange(start: TextPosition(line: lineIdx, character: indent),
                                                      end: TextPosition(line: lineIdx, character: max(len, indent + 1))),
                                     severity: sev, message: msg, source: "php -l"))
        }
        // PHP says it twice when it also logs its errors.
        var seen = Set<Diagnostic>()
        return result.filter { seen.insert($0).inserted }
    }
}

extension PHPFileSymbols {
    /// Converts extracted records into SymbolInfo values for one file (used by File Structure without a server).
    func symbolInfos(path: String) -> [SymbolInfo] {
        symbols.map { r in
            let pos = TextPosition(line: r.line, character: r.column)
            let display = r.container != nil ? "  \(r.name)" : r.name
            return SymbolInfo(name: display, qualifiedName: r.qualifiedName, kind: r.kind,
                              location: SourceLocation(path: path, range: TextRange(start: pos, end: pos)))
        }
    }
}
