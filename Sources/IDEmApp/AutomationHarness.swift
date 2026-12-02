import AppKit
import IDEmCore

/// Development harness, active only when `IDEM_AUTOMATION_DIR` is set.
/// Reads commands from `<dir>/commands` (one per line, file is consumed) and writes window snapshots
/// to `<dir>/<name>.png`. Commands:
///   snapshot <name>            render every visible window
///   action <selector:>         send a menu action through the responder chain
///   open <path>                open file in key project window
///   type <text>                insert text in the focused text view
///   key <chars> [cmd,shift,…]  synthesize a key press in the key window
///   eval-state <name>          dump a JSON-ish state summary to <name>.txt
@MainActor
final class AutomationHarness {
    static var shared: AutomationHarness?
    private let dir: URL
    private var timer: Timer?

    static func startIfRequested() {
        guard let path = ProcessInfo.processInfo.environment["IDEM_AUTOMATION_DIR"] else { return }
        shared = AutomationHarness(dir: URL(fileURLWithPath: path))
    }

    private init(dir: URL) {
        self.dir = dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    private func poll() {
        let cmdURL = dir.appendingPathComponent("commands")
        guard let text = try? String(contentsOf: cmdURL, encoding: .utf8), !text.isEmpty else { return }
        try? FileManager.default.removeItem(at: cmdURL)
        var delay = 0.0
        for line in text.split(separator: "\n").map(String.init) where !line.isEmpty {
            if line.hasPrefix("sleep ") { delay += Double(line.dropFirst(6)) ?? 0; continue }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { self.run(line) } }
            delay += 0.15
        }
    }

    private func run(_ line: String) {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        let arg = parts.count > 1 ? parts[1] : ""
        switch parts[0] {
        case "snapshot": snapshot(name: arg)
        case "action": NSApp.sendAction(Selector(arg), to: nil, from: nil)
        case "open":
            if let c = NSApp.keyWindow?.windowController as? ProjectWindowController ?? NSApp.windows.compactMap({ $0.windowController as? ProjectWindowController }).first {
                c.openFile(arg)
            }
        case "type":
            if let tv = NSApp.keyWindow?.firstResponder as? NSTextView {
                tv.insertText(arg.replacingOccurrences(of: "\\n", with: "\n"), replacementRange: NSRange(location: NSNotFound, length: 0))
            }
        case "key": key(arg)
        case "select":
            // select <offset> [length]
            let nums = arg.split(separator: " ").compactMap { Int($0) }
            if let tv = NSApp.keyWindow?.firstResponder as? NSTextView, let o = nums.first {
                tv.setSelectedRange(NSRange(location: o, length: nums.count > 1 ? nums[1] : 0))
            }
        case "eval-state": dumpState(name: arg)
        case "quit": NSApp.terminate(nil)
        case "db":
            if let c = NSApp.windows.compactMap({ $0.windowController as? ProjectWindowController }).first,
               let panel = c.databasePanel, let id = panel.connectionIDs.first {
                panel.openConsole(connection: id, database: nil, sql: arg, run: true)
            }
        case "appearance":
            NSApp.appearance = NSAppearance(named: arg == "light" ? .aqua : .darkAqua)
        case "worktree":
            NSApp.windows.compactMap({ $0.windowController as? ProjectWindowController }).first?.switchToWorktree(path: canonicalPath(arg))
        case "texts":
            var out = ""
            func walk(_ v: NSView) {
                if let t = v as? NSTextField, !t.stringValue.isEmpty, !t.isHiddenOrHasHiddenAncestor { out += "[\(t.frame.width)x\(t.frame.height)] \(t.stringValue)\n" }
                v.subviews.forEach(walk)
            }
            for w in NSApp.windows where w.isVisible { if let c = w.contentView { walk(c) } }
            try? out.write(to: dir.appendingPathComponent("texts.txt"), atomically: true, encoding: .utf8)
        case "select-row":
            // select-row <tableIndex> <row>  (tables in window order, NSOutlineViews excluded)
            let nums = arg.split(separator: " ").compactMap { Int($0) }
            var tables: [NSTableView] = []
            func walk(_ v: NSView) { if let t = v as? NSTableView, !(t is NSOutlineView) { tables.append(t) }; v.subviews.forEach(walk) }
            if let c = NSApp.keyWindow?.contentView { walk(c) }
            if nums.count == 2, tables.indices.contains(nums[0]) {
                tables[nums[0]].selectRowIndexes([nums[1]], byExtendingSelection: false)
            }
        case "tables":
            var out = ""
            func walk(_ v: NSView, _ depth: Int) {
                if let t = v as? NSTableView {
                    out += "\(type(of: t)) rows=\(t.numberOfRows) frame=\(t.frame) cols=\(t.tableColumns.map { $0.width }) visible=\(t.visibleRect) hidden=\(t.isHiddenOrHasHiddenAncestor) win=\(t.window != nil)\n"
                }
                v.subviews.forEach { walk($0, depth + 1) }
            }
            for w in NSApp.windows where w.isVisible { if let c = w.contentView { walk(c, 0) } }
            try? out.write(to: dir.appendingPathComponent("tables.txt"), atomically: true, encoding: .utf8)
        case "term":
            if let c = NSApp.windows.compactMap({ $0.windowController as? ProjectWindowController }).first {
                if arg.isEmpty {
                    try? c.terminalPanel.activeBufferText().write(to: dir.appendingPathComponent("terminal.txt"), atomically: true, encoding: .utf8)
                } else {
                    c.terminalPanel.send(arg.replacingOccurrences(of: "\\n", with: "\n"))
                }
            }
        default: break
        }
    }

    private func key(_ spec: String) {
        let parts = spec.split(separator: " ").map(String.init)
        guard let chars = parts.first, let window = NSApp.keyWindow else { return }
        var flags: NSEvent.ModifierFlags = []
        for m in (parts.count > 1 ? parts[1] : "").split(separator: ",") {
            switch m { case "cmd": flags.insert(.command); case "shift": flags.insert(.shift); case "opt": flags.insert(.option); case "ctrl": flags.insert(.control); default: break }
        }
        let c = chars == "space" ? " " : (chars == "enter" ? "\r" : (chars == "esc" ? "\u{1b}" : (chars == "tab" ? "\t" : chars)))
        let codes: [String: UInt16] = ["\r": 36, "\u{1b}": 53, "\t": 48, " ": 49]
        guard let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, characters: c, charactersIgnoringModifiers: c,
                                        isARepeat: false, keyCode: codes[c] ?? 0) else { return }
        if !flags.isEmpty, NSApp.mainMenu?.performKeyEquivalent(with: ev) == true { return }
        if !flags.isEmpty, window.performKeyEquivalent(with: ev) { return }
        window.sendEvent(ev)
    }

    func snapshot(name: String) {
        for (i, w) in NSApp.windows.enumerated() where w.isVisible && w.frame.width > 50 {
            guard let view = w.contentView?.superview ?? w.contentView else { continue }
            let pdf = view.dataWithPDF(inside: view.bounds)
            try? pdf.write(to: dir.appendingPathComponent("\(name)-\(i).pdf"))
        }
    }

    private func dumpState(name: String) {
        var out = ""
        for w in NSApp.windows where w.isVisible {
            out += "window: \(w.title) key=\(w.isKeyWindow)\n"
            out += "  firstResponder: \(String(describing: w.firstResponder.map { type(of: $0) }))\n"
            if let c = w.windowController as? ProjectWindowController, let cur = c.current {
                out += "  worktree: \(cur.path)\n  tabs: \(cur.documents.map(\.name))\n  active: \(cur.activeDocument?.name ?? "-")\n"
                out += "  indexReady: \(cur.indexReady) progress: \(String(describing: cur.indexProgress))\n"
                out += "  debug: \(String(describing: c.debugSession?.state))\n"
                out += "  worktrees: \(c.worktrees.map(\.displayName))\n"
                out += "  status: branch='\(c.statusBar.branch.title)' progress='\(c.statusBar.progress.stringValue)' server='\(c.statusBar.server.title)' problems='\(c.statusBar.problems.stringValue)' pos='\(c.statusBar.position.stringValue)' blame='\(c.statusBar.blame.stringValue)'\n"
                out += "  rightSplit=\(c.rightSplit.frame) sub=\(c.rightSplit.arrangedSubviews.map { $0.frame }) hidden=\(c.bottomContainer.isHidden)\n"
                out += "  frames: tree=\(c.fileTree.frame) editorArea=\(c.editorArea.frame) split=\(c.mainSplit.frame)\n"
                if let d = cur.activeDocument {
                    out += "  editor=\(d.editor.frame) tv=\(d.editor.textView.frame) sv=\(d.editor.textView.enclosingScrollView?.frame ?? .zero) len=\((d.text as NSString).length) color=\(String(describing: d.editor.textView.textColor)) inWindow=\(d.editor.window != nil)\n"
                    if let lm = d.editor.textView.layoutManager {
                        var colors: [String] = []
                        let ns = d.text as NSString
                        for word in ["<?php", "use", "Route", "'/users'", "$users", "//", "class", "function"] {
                            let r = ns.range(of: word)
                            guard r.location != NSNotFound else { continue }
                            let c = lm.temporaryAttribute(.foregroundColor, atCharacterIndex: r.location, effectiveRange: nil) as? NSColor
                            colors.append("\(word)=\(c.map { String(format: "#%02x%02x%02x", Int($0.redComponent*255), Int($0.greenComponent*255), Int($0.blueComponent*255)) } ?? "none")")
                        }
                        out += "  tokenColors: \(colors.joined(separator: " "))\n"
                    }
                    out += "  diagnostics: \(d.diagnostics.map { "\($0.range.start.line + 1): \($0.message)" })\n"
                    out += "  dirty: \(d.isDirty) cursor: \(d.editor.selectedRange)\n"
                }
            }
        }
        try? out.write(to: dir.appendingPathComponent("\(name).txt"), atomically: true, encoding: .utf8)
    }
}
