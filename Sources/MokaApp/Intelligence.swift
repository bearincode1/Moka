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
        ctx.lsp.onStatusChange = { [weak self] _, _ in self?.updateStatusBar() }
    }

    func documentOpened(_ doc: Document, in ctx: WorktreeContext) {
        doc.editor.contextMenuExtender = { [weak self] menu in self?.extendEditorMenu(menu) }
        attachBreakpoints(doc)
        attachBlame(doc)
        loadBlame(doc)
        Task { await self.lspOpen(doc, in: ctx) }
        refreshLineChanges(doc)
        scheduleLint(doc)
        runStaticAnalysis(doc)
    }

    func lspOpen(_ doc: Document, in ctx: WorktreeContext) async {
        guard !doc.lspOpened, let client = await ctx.lsp.client(for: doc.language) else { updateStatusBar(); return }
        doc.lspOpened = true
        await client.didOpen(path: doc.path, language: doc.language, text: doc.text)
        updateStatusBar()
    }

    func documentClosed(_ doc: Document, in ctx: WorktreeContext) {
        changeTasks[doc.path]?.cancel()
        lintTasks[doc.path]?.cancel()
        guard doc.lspOpened else { return }
        doc.lspOpened = false
        Task { if let c = await ctx.lsp.client(for: doc.language) { await c.didClose(path: doc.path) } }
    }

    func documentSaved(_ doc: Document) {
        let ctx = contexts.values.first { $0.documents.contains { $0 === doc } } ?? current!
        let text = doc.text
        Task {
            if doc.lspOpened, let c = await ctx.lsp.client(for: doc.language) { await c.didSave(path: doc.path, text: text) }
            if doc.language == .php, let index = ctx.index { await index.update(path: doc.path, text: text) }
        }
        if [.php, .yaml, .twig, .blade].contains(doc.language) || doc.name.hasPrefix(".env") { ctx.navigator?.refresh() }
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
        guard doc.language == .php, settings.isEnabled(.diagnostics), Shell.which("php") != nil else { return }
        lintTasks[doc.path]?.cancel()
        lintTasks[doc.path] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
            guard !Task.isCancelled else { return }
            let text = doc.text
            guard let r = try? await Shell.run("php", ["-l", "-d", "display_errors=stderr", "-d", "error_reporting=E_ALL"], stdin: text),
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
            let ns = d.text as NSString
            for diag in d.diagnostics.sorted(by: { $0.range.start < $1.range.start }) {
                let icon = diag.severity == .error ? "⛔" : (diag.severity == .warning ? "⚠︎" : "ℹ︎")
                _ = ns
                lines.append(ResultLine(path: d.path, line: diag.range.start.line, column: diag.range.start.character, length: 0,
                                        text: "\(icon) \(diag.message)\(diag.source.map { "  [\($0)]" } ?? "")"))
            }
        }
        problemsPanel.show(title: "PROBLEMS · \(lines.count) in open files", root: current.path, results: lines)
    }
}

// MARK: - CodeEditorDelegate

extension ProjectWindowController: @MainActor CodeEditorDelegate {
    func document(for editor: CodeEditorView) -> (Document, WorktreeContext)? {
        for ctx in contexts.values {
            if let d = ctx.documents.first(where: { $0.editor === editor || $0.clone === editor }) { return (d, ctx) }
        }
        return nil
    }

    func editorTextDidChange(_ editor: CodeEditorView) {
        guard let (doc, _) = document(for: editor) else { return }
        doc.markDirty()
        documentTextChanged(doc)
        doc.markdownView?.refresh()
        scheduleIdleSave(doc)
    }

    func editorSelectionDidChange(_ editor: CodeEditorView) {
        editorGainedFocus(editor)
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
        let path = doc.path
        let pos = text.position(ofUTF16Offset: offset)
        Task {
            // 1. Framework strings: route('…'), config('…'), view('…'), twig templates …
            if let nav = ctx.navigator, [.php, .blade, .twig, .yaml].contains(doc.language) {
                let items = nav.completions(in: text, path: path, language: doc.language, offset: offset)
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

    func editor(_ editor: CodeEditorView, goToDefinitionAt offset: Int) {
        guard let (doc, ctx) = document(for: editor) else { return }
        let text = doc.text
        Task {
            var results: [SourceLocation] = []
            if let nav = ctx.navigator, [.php, .blade, .twig, .yaml].contains(doc.language) {
                results = nav.definitions(in: text, path: doc.path, language: doc.language, offset: offset)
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
        let words = Set(text.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_" || $0 == "$") }).map(String.init))
        let lp = prefix.lowercased()
        for w in words where w.count > prefix.count && w.lowercased().hasPrefix(lp) && !seen.contains(w) {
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
                                                  excluded: self.settings.excludedFolders + self.projectSettings.excludedFolders + ["vendor"])
            }
            self.setBottomTool(.find)
            self.findPanel.show(title: "USAGES OF \(word) · \(results.count)\(locs.isEmpty ? " (text search)" : "")", root: ctx.path, results: results)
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
            return Self.rankFiles(q, files: files, recent: Array(recent), root: ctx.path).map { rel in
                PaletteItem(title: (rel as NSString).lastPathComponent, subtitle: (rel as NSString).deletingLastPathComponent, icon: "doc") {
                    self.openFile(ctx.path + "/" + rel)
                }
            }
        }
    }

    static func rankFiles(_ q: String, files: [String], recent: [String], root: String) -> [String] {
        if q.isEmpty { return recent.map { $0.hasPrefix(root + "/") ? String($0.dropFirst(root.count + 1)) : $0 } }
        let query = q.replacingOccurrences(of: " ", with: "")
        let hasSlash = query.contains("/")
        var scored: [(String, Int)] = []
        scored.reserveCapacity(256)
        for f in files {
            let name = (f as NSString).lastPathComponent
            var best: Int?
            if let s = Fuzzy.score(query, name) { best = s * 3 + (name.lowercased().hasPrefix(query.lowercased()) ? 500 : 0) }
            if hasSlash || best == nil, let s = Fuzzy.score(query, f) { best = max(best ?? 0, s) }
            guard var score = best else { continue }
            if f.hasPrefix("vendor/") || f.hasPrefix("node_modules/") { score -= 200 }
            scored.append((f, score))
        }
        return scored.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.count < $1.0.count }.prefix(100).map(\.0)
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
            ConsoleSearch.Source(store: ConnectionStore(fileURL: databaseStoreURL)) { [weak self] f in
                guard let self else { return }
                self.showTool(.database)
                self.databasePanel?.openConsoleFile(f)
            },
            ConsoleSearch.Source(store: ConnectionStore(fileURL: AppEnvironment.shared.store.baseURL.appendingPathComponent("databases.json"))) { f in
                AppDelegate.showGlobalDatabaseWindow().openConsole(f)
            },
        ]
        palette.show(over: window, title: "Search Everywhere — files, classes, symbols, actions", placeholder: "Type to search") { [weak self] q in
            guard let self else { return [] }
            var items: [PaletteItem] = []
            let files = await ctx.fileList(excluded: excluded)
            items += Self.rankFiles(q, files: files, recent: Array(recent), root: ctx.path).prefix(q.isEmpty ? 30 : 12).map { rel in
                PaletteItem(title: (rel as NSString).lastPathComponent, subtitle: (rel as NSString).deletingLastPathComponent, icon: "doc") {
                    self.openFile(ctx.path + "/" + rel)
                }
            }
            items += ConsoleSearch.items(q, sources: consoleSources, limit: q.isEmpty ? 5 : 8)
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
        return result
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
