import AppKit
import MokaCore
import MokaDatabase
import MokaLSP

/// Run configurations, test runner, formatter, rename, AI agents — all executed in the worktree's terminal
/// so output is live and interactive, like PhpStorm's Run tool window.
extension ProjectWindowController {

    // MARK: Run

    @objc func runCurrentFile(_ sender: Any?) {
        guard let doc = current.activeDocument else { return }
        guard saveIfSettled(doc) else { return }
        let rel = shellQuote(relativePath(doc.path))
        let cmd: String?
        switch doc.language {
        case .php where isTestFile(doc):
            runTestsWithResults(file: doc.path, filter: nil, python: false); return
        case .php:
            cmd = "php \(rel)"
        case .python:
            cmd = isTestFile(doc) && Shell.which("pytest") != nil ? "pytest \(rel)" : "python3 \(rel)"
        case .javascript: cmd = "node \(rel)"
        case .typescript: cmd = "npx tsx \(rel)"
        case .shell: cmd = "sh \(rel)"
        case .swift:
            cmd = FileManager.default.fileExists(atPath: current.path + "/Package.swift") ? "swift run" : "swift \(rel)"
        case .html: NSWorkspace.shared.open(URL(fileURLWithPath: doc.path)); cmd = nil
        default: cmd = nil
        }
        guard let cmd else { NSSound.beep(); return }
        runInTerminal(cmd, label: "Run \(doc.name)")
    }

    @objc func runTestAtCursor(_ sender: Any?) {
        guard let doc = current.activeDocument else { return }
        guard saveIfSettled(doc) else { return }
        switch doc.language {
        case .php: runTestsWithResults(file: doc.path, filter: enclosingFunctionName(doc), python: false)
        case .python: runTestsWithResults(file: doc.path, filter: enclosingFunctionName(doc), python: true)
        default: runCurrentFile(sender)
        }
    }

    @objc func runTestFile(_ sender: Any?) {
        guard let doc = current.activeDocument else { return }
        guard saveIfSettled(doc) else { return }
        runTestsWithResults(file: doc.path, filter: nil, python: doc.language == .python)
    }

    @objc func runAllTests(_ sender: Any?) {
        let root = current.path
        let fm = FileManager.default
        if ["vendor/bin/pest", "vendor/bin/phpunit", "bin/phpunit"].contains(where: { fm.fileExists(atPath: root + "/" + $0) }) {
            runTestsWithResults(file: nil, filter: nil, python: false)
        } else if Shell.which("pytest") != nil, fm.fileExists(atPath: root + "/pyproject.toml") || fm.fileExists(atPath: root + "/pytest.ini") || fm.fileExists(atPath: root + "/tests") {
            runTestsWithResults(file: nil, filter: nil, python: true)
        } else if fm.fileExists(atPath: root + "/Package.swift") {
            runInTerminal("swift test", label: "swift test")
        } else if fm.fileExists(atPath: root + "/package.json") {
            runInTerminal("npm test", label: "npm test")
        } else { NSSound.beep() }
    }

    @objc func rerunLast(_ sender: Any?) {
        guard let last = lastRunCommand else { NSSound.beep(); return }
        runInTerminal(last, label: "Rerun")
    }

    /// Lists composer scripts, npm scripts, artisan / bin/console commands and lets you run one.
    @objc func runAnything(_ sender: Any?) {
        let root = current.path
        Task { [self] in
            var items: [PaletteItem] = []
            func add(_ title: String, _ sub: String, _ cmd: String, icon: String = "play.fill") {
                items.append(PaletteItem(title: title, subtitle: sub, icon: icon) { [weak self] in self?.runInTerminal(cmd, label: title) })
            }
            if let json = readJSON(root + "/composer.json"), let scripts = json["scripts"] as? [String: Any] {
                for k in scripts.keys.sorted() where !k.hasPrefix("pre-") && !k.hasPrefix("post-") { add("composer \(k)", "composer.json script", "composer \(k)") }
            }
            if let json = readJSON(root + "/package.json"), let scripts = json["scripts"] as? [String: Any] {
                let runner = FileManager.default.fileExists(atPath: root + "/yarn.lock") ? "yarn" :
                    (FileManager.default.fileExists(atPath: root + "/pnpm-lock.yaml") ? "pnpm" : "npm run")
                for k in scripts.keys.sorted() { add("\(runner) \(k)", (scripts[k] as? String) ?? "package.json script", "\(runner) \(k)") }
            }
            if FileManager.default.fileExists(atPath: root + "/Package.swift") {
                add("swift build", "SwiftPM", "swift build", icon: "hammer")
                add("swift test", "SwiftPM", "swift test", icon: "checkmark.diamond")
                add("swift run", "SwiftPM", "swift run")
            }
            add("composer install", "Composer", "composer install", icon: "shippingbox")
            add("composer update", "Composer", "composer update", icon: "shippingbox")
            if FileManager.default.fileExists(atPath: root + "/artisan") {
                for c in await consoleCommands(root: root, php: ["artisan", "list", "--format=json"]) { add("artisan \(c)", "Laravel", "php artisan \(c)", icon: "terminal") }
            }
            if FileManager.default.fileExists(atPath: root + "/bin/console") {
                for c in await consoleCommands(root: root, php: ["bin/console", "list", "--format=json"]) { add("console \(c)", "Symfony", "php bin/console \(c)", icon: "terminal") }
            }
            if FileManager.default.fileExists(atPath: root + "/docker-compose.yml") || FileManager.default.fileExists(atPath: root + "/compose.yaml") {
                add("docker compose up -d", "Docker", "docker compose up -d", icon: "shippingbox")
                add("docker compose down", "Docker", "docker compose down", icon: "shippingbox")
            }
            if FileManager.default.fileExists(atPath: root + "/Makefile"), let mk = try? String(contentsOfFile: root + "/Makefile", encoding: .utf8) {
                for line in mk.split(separator: "\n") where !line.hasPrefix("\t") && !line.hasPrefix(".") && line.contains(":") && !line.contains("=") {
                    let target = line.split(separator: ":")[0].trimmingCharacters(in: .whitespaces)
                    if !target.isEmpty && !target.contains(" ") && !target.contains("$") { add("make \(target)", "Makefile", "make \(target)", icon: "hammer") }
                }
            }
            palette.showList(over: window, title: "Run Anything — composer, npm, artisan, console, make", items: items)
        }
    }

    private func consoleCommands(root: String, php: [String]) async -> [String] {
        guard let r = try? await Shell.run("php", php, cwd: root), r.succeeded,
              let data = r.stdout.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cmds = json["commands"] as? [[String: Any]] else { return [] }
        return cmds.compactMap { $0["name"] as? String }.filter { !$0.hasPrefix("_") }
    }

    func readJSON(_ path: String) -> [String: Any]? {
        guard let d = FileManager.default.contents(atPath: path) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    func runInTerminal(_ command: String, label: String) {
        lastRunCommand = command
        setBottomTool(.terminal)
        terminalPanel.show(worktreePath: current.path)
        // Use a dedicated "Run" tab so repeated runs don't pile up in the user's shell tab.
        terminalPanel.runInDedicatedTab(named: "Run", command: command)
    }

    private func isTestFile(_ doc: Document) -> Bool {
        doc.name.hasSuffix("Test.php") || doc.path.contains("/tests/") || doc.name.hasPrefix("test_") || doc.name.hasSuffix("_test.py")
    }

    private func testCommand(filter: String?, file: Document) -> String {
        let root = current.path
        let rel = shellQuote(relativePath(file.path))
        let f = filter.map { " --filter \(shellQuote($0))" } ?? ""
        if FileManager.default.fileExists(atPath: root + "/vendor/bin/pest") { return "vendor/bin/pest \(rel)\(f)" }
        if FileManager.default.fileExists(atPath: root + "/vendor/bin/phpunit") { return "vendor/bin/phpunit \(rel)\(f)" }
        if FileManager.default.fileExists(atPath: root + "/bin/phpunit") { return "bin/phpunit \(rel)\(f)" }
        return "phpunit \(rel)\(f)"
    }

    /// Name of the function/method (or Pest `it('…')`/`test('…')`) the cursor is in.
    func enclosingFunctionName(_ doc: Document) -> String? {
        let ns = doc.text as NSString
        let upTo = ns.substring(to: min(doc.editor.selectedRange.location + 1, ns.length))
        let patterns = [#"function\s+([A-Za-z0-9_]+)\s*\("#, #"def\s+([A-Za-z0-9_]+)\s*\("#, #"(?:it|test)\(\s*['"]([^'"]+)['"]"#]
        var best: (Int, String)?
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p) else { continue }
            for m in re.matches(in: upTo, range: NSRange(location: 0, length: (upTo as NSString).length)) {
                let name = (upTo as NSString).substring(with: m.range(at: 1))
                if best == nil || m.range.location > best!.0 { best = (m.range.location, name) }
            }
        }
        return best?.1
    }

    // MARK: Reformat code (Pint / php-cs-fixer / Prettier / Black / Ruff)

    @objc func reformatCode(_ sender: Any?) {
        // A SQL console formats itself (⌥⌘L), like ⌘⇧↩ does inside it.
        if SQLReformat.reformatConsole(containing: NSApp.keyWindow?.firstResponder) { return }
        guard let doc = current.activeDocument else { return }
        if doc.language == .sql {
            _ = focusEditorToEdit()
            if !SQLReformat.format(doc.editor.textView) { NSSound.beep() }
            return
        }
        let root = current.path
        let fm = FileManager.default
        let tool: (String, [String])?
        switch doc.language {
        case .php:
            if fm.fileExists(atPath: root + "/vendor/bin/pint") { tool = (root + "/vendor/bin/pint", []) }
            else if fm.fileExists(atPath: root + "/vendor/bin/php-cs-fixer") { tool = (root + "/vendor/bin/php-cs-fixer", ["fix", "--quiet"]) }
            else if Shell.which("pint") != nil { tool = ("pint", []) }
            else if Shell.which("php-cs-fixer") != nil { tool = ("php-cs-fixer", ["fix", "--quiet"]) }
            else { tool = nil }
        case .javascript, .typescript, .css, .html, .json, .yaml, .markdown:
            if fm.fileExists(atPath: root + "/node_modules/.bin/prettier") { tool = (root + "/node_modules/.bin/prettier", ["--write"]) }
            else if Shell.which("prettier") != nil { tool = ("prettier", ["--write"]) }
            else if ESLint.find(for: doc.path, root: root) != nil { fixESLintProblems(sender); return }
            else { tool = nil }
        case .python:
            if Shell.which("ruff") != nil { tool = ("ruff", ["format"]) }
            else if Shell.which("black") != nil { tool = ("black", ["-q"]) }
            else { tool = nil }
        default: tool = nil
        }
        guard let (exe, args) = tool else {
            let a = NSAlert()
            a.messageText = "No formatter found for \(doc.language.displayName)"
            a.informativeText = "Moka uses the project's own formatter: Laravel Pint or PHP-CS-Fixer for PHP, Prettier or ESLint for JS, Prettier for CSS/HTML, Ruff or Black for Python."
            a.runInStyle()
            return
        }
        guard saveIfSettled(doc) else { return }
        statusBar.progress.stringValue = "Formatting…"
        Task {
            let r = try? await Shell.run(exe, args + [doc.path], cwd: root)
            statusBar.progress.stringValue = ""
            if let r, !r.succeeded, !r.stderr.isEmpty {
                let a = NSAlert(); a.messageText = "Formatter failed"; a.informativeText = String(r.stderr.prefix(2000)); a.runInStyle()
            }
            if doc.reloadFromDiskIfClean() { documentReloaded(doc) }
        }
    }

    // MARK: Rename (⇧F6) via language server

    @objc func renameSymbol(_ sender: Any?) {
        guard let doc = current.activeDocument else { return }
        let ctx = current!
        let offset = doc.editor.selectedRange.location
        guard let old = Self.word(in: doc.text, at: offset) else { NSSound.beep(); return }
        if PHPFileRename.isClassOfItsFile(old, at: doc.text.position(ofUTF16Offset: offset).line, in: doc.text, path: doc.path) {
            let form = FormPanel(title: "Rename “\(old)”", message: "Its file takes the new name too. You see every change before any is made.",
                                 fields: [.text("New name", initial: old)], confirm: "Show Changes")
            guard let name = form.runModal()?[0].trimmingCharacters(in: .whitespaces), !name.isEmpty, name != old else { return }
            guard PHPFileRename.isName(name) else { NSSound.beep(); return }
            return rename(doc.path, to: (doc.path as NSString).deletingLastPathComponent + "/\(name).php")
        }
        let form = FormPanel(title: "Rename “\(old)”",
                             message: "Updates every reference the language server knows about. Unsaved files are saved first.",
                             fields: [.text("New name", initial: old.hasPrefix("$") ? String(old.dropFirst()) : old)], confirm: "Rename")
        guard let r = form.runModal(), !r[0].isEmpty else { return }
        let newName = r[0]
        Task {
            guard let client = await ctx.lsp.client(for: doc.language) else {
                let b = NSAlert(); b.messageText = "Rename needs a language server"; b.informativeText = "Enable PHP Intelligence and install Intelephense (premium) or Phpactor."; b.runInStyle(); return
            }
            if !doc.lspOpened { await self.lspOpen(doc, in: ctx) } else { await client.didChange(path: doc.path, text: doc.text) }
            do {
                let edits = try await client.rename(path: doc.path, position: doc.text.position(ofUTF16Offset: offset), newName: newName)
                guard !edits.isEmpty else { NSSound.beep(); return }
                let unsaved = self.applyWorkspaceEdit(edits, in: ctx)
                self.statusBar.progress.stringValue = "Renamed in \(edits.count) file(s)"
                    + (unsaved.isEmpty ? "" : ". " + Self.notSaved(unsaved))
            } catch {
                NSAlert(error: error).runInStyle()
            }
        }
    }

    /// Edits the files and saves them. Those that another program changed too stay unsaved, with the bar that asks which
    /// version stays, and are returned.
    @discardableResult
    func applyWorkspaceEdit(_ edits: [String: [(TextRange, String)]], in ctx: WorktreeContext) -> [Document] {
        var unsaved: [Document] = []
        for (path, changes) in edits {
            // Apply bottom-up so earlier offsets stay valid.
            let sorted = changes.sorted { $0.0.start > $1.0.start }
            if let doc = ctx.document(for: path) ?? openDocument(path, in: ctx, activate: false) {
                let tv = doc.editor.textView
                let text = tv.string
                doc.catchUp {   // the tab in front stays there
                    for (range, newText) in sorted {
                        let s = text.utf16Offset(of: range.start), e = text.utf16Offset(of: range.end)
                        let r = NSRange(location: s, length: max(0, e - s))
                        if tv.shouldChangeText(in: r, replacementString: newText) {
                            tv.textStorage?.replaceCharacters(in: r, with: newText)
                            tv.didChangeText()
                        }
                    }
                }
                if !saveIfSettled(doc) { unsaved.append(doc) }
            }
        }
        refreshEditorArea()
        return unsaved
    }
}

extension ProjectWindowController {
    @objc func showGitTool(_ sender: Any?) { toggleBottomTool(.git) }
    @objc func showDatabaseTool(_ sender: Any?) { toggleBottomTool(.database) }
    @objc func showProblemsTool(_ sender: Any?) { toggleBottomTool(.problems) }
}

extension ProjectWindowController {
    /// PhpStorm's TODO tool window: TODO / FIXME / XXX / HACK comments in project sources.
    @objc func showTodos(_ sender: Any?) {
        let ctx = current!
        let excluded = settings.excludedFolders + projectSettings.excludedFolders + ["vendor", "node_modules", "public/build"]
        Task {
            let results = await ProjectSearch.run(query: #"\b(TODO|FIXME|XXX|HACK)\b"#, root: ctx.path, caseSensitive: true, regex: true, excluded: excluded).lines
            setBottomTool(.find)
            showList(title: "To Do  ·  \(ResultsPanel.count(results.count, "comment"))", root: ctx.path, results: results, empty: "No TODO comments")
        }
    }
}

// MARK: - Context actions (⌥↩): quick-fixes, imports, generate code, refactorings from the language server
extension ProjectWindowController {
    @objc func showContextActions(_ sender: Any?) {
        guard let doc = current.activeDocument else { return }
        let ctx = current!
        let editor = focusedEditor ?? doc.editor
        let text = doc.text
        let sel = editor.selectedRange
        let range = TextRange(start: text.position(ofUTF16Offset: sel.location), end: text.position(ofUTF16Offset: NSMaxRange(sel)))
        let line = range.start.line
        let diags = doc.diagnostics.filter { $0.range.start.line <= line && $0.range.end.line >= line }
        let fixes = !diags.contains { $0.source == "eslint" } ? [] : [
            PaletteItem(title: "Fix ESLint Problems in This File", subtitle: "eslint --fix", icon: "wrench.and.screwdriver") { [weak self] in self?.fixESLintProblems(nil) }]
        Task { [self] in
            guard let client = await ctx.lsp.client(for: doc.language) else {
                if !fixes.isEmpty { palette.showList(over: window, title: "Context Actions", items: fixes); return }
                statusBar.progress.stringValue = "Context actions need a language server (Settings › Plugins)"
                NSSound.beep(); return
            }
            if !doc.lspOpened { await lspOpen(doc, in: ctx) } else { await client.didChange(path: doc.path, text: text) }
            await client.setApplyEditHandler { edits in
                Task { @MainActor [weak self] in self?.applyWorkspaceEdit(edits, in: ctx) }
            }
            let actions = ((try? await client.codeActions(path: doc.path, range: range, diagnostics: diags)) ?? [])
                .sorted { ($0.isPreferred ? 0 : 1, $0.kind ?? "~") < ($1.isPreferred ? 0 : 1, $1.kind ?? "~") }
            guard !actions.isEmpty || !fixes.isEmpty else {
                statusBar.progress.stringValue = "No context actions here"
                return
            }
            palette.showList(over: window, title: "Context Actions", items: fixes + actions.map { a in
                let icon = (a.kind ?? "").hasPrefix("quickfix") ? "wrench.and.screwdriver" : ((a.kind ?? "").hasPrefix("refactor") ? "arrow.triangle.2.circlepath" : "lightbulb")
                return PaletteItem(title: a.title, subtitle: a.kind ?? "action", icon: icon) { [weak self] in
                    Task { await self?.perform(a, client: client, ctx: ctx) }
                }
            })
        }
    }

    func perform(_ action: CodeAction, client: LSPClient, ctx: WorktreeContext) async {
        var a = action
        if a.edit.isEmpty, a.command == nil { a = (try? await client.resolve(a)) ?? a }
        if !a.edit.isEmpty { applyWorkspaceEdit(a.edit, in: ctx) }
        if let cmd = a.command {
            do { try await client.executeCommand(cmd.name, arguments: cmd.arguments) }
            catch { NSAlert(error: error).runInStyle() }
        }
    }

    /// ⌃⌥O: organize/clean up imports via the server's source.organizeImports action.
    @objc func optimizeImports(_ sender: Any?) {
        guard let doc = current.activeDocument else { return }
        let ctx = current!
        let text = doc.text
        let end = text.position(ofUTF16Offset: (text as NSString).length)
        Task { [self] in
            guard let client = await ctx.lsp.client(for: doc.language) else { NSSound.beep(); return }
            if !doc.lspOpened { await lspOpen(doc, in: ctx) } else { await client.didChange(path: doc.path, text: text) }
            await client.setApplyEditHandler { edits in Task { @MainActor [weak self] in self?.applyWorkspaceEdit(edits, in: ctx) } }
            let actions = (try? await client.codeActions(path: doc.path, range: TextRange(start: TextPosition(line: 0, character: 0), end: end), diagnostics: [])) ?? []
            if let organize = actions.first(where: { ($0.kind ?? "").hasPrefix("source.organizeImports") || $0.title.localizedCaseInsensitiveContains("import") }) {
                await perform(organize, client: client, ctx: ctx)
            } else {
                statusBar.progress.stringValue = "The language server offers no import clean-up here"
            }
        }
    }
}
