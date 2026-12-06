import AppKit
import IDEmCore
import IDEmDebug

/// Xdebug integration: breakpoints in the gutter, the Debug tool window, path mappings (Docker) and stepping keys.
extension ProjectWindowController {
    private var breakpointsKey: String { "IDEmBreakpoints:\(project.id.uuidString)" }
    private var mappingsKey: String { "IDEmPathMappings:\(project.id.uuidString)" }

    /// path -> zero-based lines
    var breakpoints: [String: Set<Int>] {
        get {
            guard let d = UserDefaults.standard.dictionary(forKey: breakpointsKey) as? [String: [Int]] else { return [:] }
            return d.mapValues(Set.init)
        }
        set {
            UserDefaults.standard.set(newValue.filter { !$0.value.isEmpty }.mapValues { Array($0).sorted() }, forKey: breakpointsKey)
        }
    }

    var pathMappings: [PathMapping] {
        get {
            if let d = UserDefaults.standard.data(forKey: mappingsKey), let m = try? JSONDecoder().decode([PathMapping].self, from: d) { return m }
            return Self.detectDockerMappings(root: project.rootPath)
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: mappingsKey) }
    }

    /// Reads `volumes: - ./:/var/www/html` style entries from docker-compose files.
    static func detectDockerMappings(root: String) -> [PathMapping] {
        var result: [PathMapping] = []
        for f in ["docker-compose.yml", "docker-compose.yaml", "compose.yml", "compose.yaml", "docker-compose.override.yml"] {
            guard let text = try? String(contentsOfFile: root + "/" + f, encoding: .utf8) else { continue }
            for raw in text.split(separator: "\n") {
                var line = raw.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("- ") else { continue }
                line = String(line.dropFirst(2)).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                let parts = line.split(separator: ":").map(String.init)
                guard parts.count >= 2, parts[0].hasPrefix("."), parts[1].hasPrefix("/") else { continue }
                let local = canonicalPath((root as NSString).appendingPathComponent(parts[0]))
                if !result.contains(where: { $0.serverPath == parts[1] }) { result.append(PathMapping(serverPath: parts[1], localPath: local)) }
            }
        }
        return result
    }

    func allBreakpoints() -> [Breakpoint] {
        breakpoints.flatMap { path, lines in lines.map { Breakpoint(path: path, line: $0) } }
    }

    /// Called from documentOpened: restore gutter breakpoints and wire toggling.
    func attachBreakpoints(_ doc: Document) {
        doc.editor.breakpointLines = breakpoints[doc.path] ?? []
        doc.editor.onBreakpointToggle = { [weak self, weak doc] _ in
            guard let self, let doc else { return }
            var all = self.breakpoints
            all[doc.path] = doc.editor.breakpointLines
            self.breakpoints = all
            self.debugSession?.setBreakpoints(self.allBreakpoints())
        }
    }

    func ensureDebugSession() -> DebugSession {
        if let s = debugSession { return s }
        var mappings = pathMappings
        // If the project folder is reached through a symlink, PHP sees the physical path; map it back.
        if let real = realpath(project.rootPath, nil) {
            let physical = String(cString: real)
            free(real)
            if physical != project.rootPath, !mappings.contains(where: { $0.serverPath == physical }) {
                mappings.append(PathMapping(serverPath: physical, localPath: project.rootPath))
            }
        }
        let s = DebugSession(port: 9003, mappings: mappings)
        s.onStateChange = { [weak self] state in self?.debugStateChanged(state) }
        debugSession = s
        let panel = DebugPanel(session: s)
        panel.setProjectRoot(project.rootPath)
        panel.onNavigate = { [weak self] path, line in self?.showExecutionPoint(path: path, line: line) }
        panel.onRequestPathMappings = { [weak self] in self?.editPathMappings() }
        debugPanel = panel
        s.setBreakpoints(allBreakpoints())
        return s
    }

    func debugStateChanged(_ state: DebugState) {
        if case .paused = state {
            NSApp.requestUserAttention(.informationalRequest)
            if activeTool != .debug { setBottomTool(.debug) }
        } else {
            clearExecutionLines()
        }
        updateStatusBar()
    }

    func showExecutionPoint(path: String, line: Int) {
        clearExecutionLines()
        openFile(path, line: line)
        if let doc = contexts.values.lazy.compactMap({ $0.document(for: canonicalPath(path)) }).first {
            doc.editor.executionLine = line
        }
        window?.makeKeyAndOrderFront(nil)
    }

    func clearExecutionLines() {
        for c in contexts.values { for d in c.documents where d.editor.executionLine != nil { d.editor.executionLine = nil } }
    }

    func editPathMappings() {
        let a = NSAlert()
        a.messageText = "Path Mappings (server → local)"
        a.informativeText = "One per line: /var/www/html => \(project.rootPath)\nNeeded when PHP runs in Docker or a VM. Detected automatically from docker-compose volumes."
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 520, height: 120))
        tv.font = .monospacedSystemFont(ofSize: UI.Font.body, weight: .regular) // font-sweep: allow debug output body
        tv.string = pathMappings.map { "\($0.serverPath) => \($0.localPath)" }.joined(separator: "\n")
        let scroll = NSScrollView(frame: tv.frame)
        scroll.documentView = tv
        scroll.hasVerticalScroller = true
        a.accessoryView = scroll
        a.addButton(withTitle: "Save"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let mappings = tv.string.split(separator: "\n").compactMap { line -> PathMapping? in
            let parts = line.components(separatedBy: "=>").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
            return PathMapping(serverPath: parts[0], localPath: (parts[1] as NSString).expandingTildeInPath)
        }
        pathMappings = mappings
        debugSession?.mappings = mappings
    }

    // MARK: Menu actions

    @objc func toggleDebugListening(_ sender: Any?) {
        let s = ensureDebugSession()
        if s.isListening {
            s.stopListening()
            statusBar.progress.stringValue = "Stopped listening for Xdebug"
        } else {
            do {
                try s.startListening()
                statusBar.progress.stringValue = "Listening for Xdebug on port 9003"
                setBottomTool(.debug)
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    @objc func toggleBreakpointAtCursor(_ sender: Any?) {
        guard let d = current.activeDocument else { return }
        let line = d.editor.cursorPosition.line
        var lines = d.editor.breakpointLines
        if lines.contains(line) { lines.remove(line) } else { lines.insert(line) }
        d.editor.breakpointLines = lines
        d.editor.onBreakpointToggle?(line)
    }

    @objc func viewBreakpoints(_ sender: Any?) {
        let items = breakpoints.flatMap { path, lines in lines.sorted().map { (path, $0) } }.sorted { $0.0 < $1.0 }
        palette.showList(over: window, title: "Breakpoints", items: items.map { path, line in
            PaletteItem(title: "\((path as NSString).lastPathComponent):\(line + 1)",
                        subtitle: Self.line(line, ofFile: path, openDocs: current.documents).trimmingCharacters(in: .whitespaces),
                        icon: "circle.fill") { [weak self] in self?.openFile(path, line: line) }
        })
    }

    @objc func removeAllBreakpoints(_ sender: Any?) {
        breakpoints = [:]
        for c in contexts.values { for d in c.documents { d.editor.breakpointLines = [] } }
        debugSession?.setBreakpoints([])
    }

    @objc func debugResume(_ sender: Any?) { debugSession?.resume() }
    @objc func debugStepOver(_ sender: Any?) { debugSession?.stepOver() }
    @objc func debugStepInto(_ sender: Any?) { debugSession?.stepInto() }
    @objc func debugStepOut(_ sender: Any?) { debugSession?.stepOut() }
    @objc func debugStop(_ sender: Any?) { debugSession?.stop() }

    /// Runs the current PHP file / test with Xdebug triggered (CLI), listening first if needed.
    @objc func debugCurrentFile(_ sender: Any?) {
        guard let doc = current.activeDocument, doc.language == .php else { NSSound.beep(); return }
        let s = ensureDebugSession()
        if !s.isListening { try? s.startListening() }
        if doc.isDirty { save(doc) }
        runInTerminal("XDEBUG_MODE=debug XDEBUG_SESSION=1 php -dxdebug.mode=debug -dxdebug.start_with_request=yes -dxdebug.client_port=9003 \(shellQuote(relativePath(doc.path)))",
                      label: "Debug \(doc.name)")
    }
}

extension ProjectWindowController {
    @objc func showDebugTool(_ sender: Any?) { toggleBottomTool(.debug) }
}
