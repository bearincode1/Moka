import AppKit
import MokaCore

/// Development harness, active only when `MOKA_AUTOMATION_DIR` is set.
/// Reads commands from `<dir>/commands` (one per line, file is consumed) and writes window snapshots
/// to `<dir>/<name>.png`. Commands:
///   snapshot <name>            render every visible window
///   action <selector:>         send a menu action through the responder chain
///   open <path>                open file in key project window
///   type <text>                insert text in the focused text view
///   key <chars> [cmd,shift,…]  synthesize a key press in the key window
///   click <title>              press the first visible button with this title or accessibility label
///   eval-state <name>          dump a JSON-ish state summary to <name>.txt
///   agents open | new-fake <scenario> | snapshot   Agents tool (new-fake needs env MOKA_FAKE_AGENT)
///   review open | run | dump                      Review tool (run needs a selected request)
@MainActor
final class AutomationHarness {
    static var shared: AutomationHarness?
    private let dir: URL
    private var timer: Timer?

    static func startIfRequested() {
        guard let path = ProcessInfo.processInfo.environment["MOKA_AUTOMATION_DIR"] else { return }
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
        case "bitmap":
            for (i, w) in NSApp.windows.enumerated() where w.isVisible && w.frame.width > 50 {
                guard let v = w.contentView?.superview ?? w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(arg)-\(i).png"))
            }
        case "bitmap-tv":
            if let c = NSApp.windows.compactMap({ $0.windowController as? ProjectWindowController }).first, let d = c.current.activeDocument {
                let v = d.editor.textView
                let r = NSRect(x: 0, y: 0, width: min(v.bounds.width, 800), height: min(v.bounds.height, 300))
                if let rep = v.bitmapImageRepForCachingDisplay(in: r) {
                    v.cacheDisplay(in: r, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(arg).png"))
                }
            }
        case "redraw":
            for w in NSApp.windows where w.isVisible {
                func mark(_ v: NSView) { v.needsDisplay = true; v.subviews.forEach(mark) }
                if let c = w.contentView { mark(c) }
                w.display()
            }
        case "bitmap-term":
            if let c = NSApp.windows.compactMap({ $0.windowController as? ProjectWindowController }).first {
                let v: NSView = c.terminalPanel
                if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                    v.cacheDisplay(in: v.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(arg).png"))
                }
                var out = ""
                func walk(_ x: NSView, _ d: Int) { guard d < 6 else { return }; out += String(repeating: "  ", count: d) + "\(type(of: x)) \(x.frame) hidden=\(x.isHidden) opaque=\(x.isOpaque)\n"; x.subviews.forEach { walk($0, d + 1) } }
                walk(v, 0)
                try? out.write(to: dir.appendingPathComponent("\(arg).txt"), atomically: true, encoding: .utf8)
            }
        case "md-scroll":
            NSApp.windows.compactMap({ $0.windowController as? ProjectWindowController }).first?
                .current.activeDocument?.markdownView?.preview.scroll(toFraction: CGFloat(Double(arg) ?? 1))
        case "md-snapshot":
            if let c = NSApp.windows.compactMap({ $0.windowController as? ProjectWindowController }).first,
               let mv = c.current.activeDocument?.markdownView {
                let url = dir.appendingPathComponent("\(arg).png")
                mv.preview.snapshotPNG { data in try? data?.write(to: url) }
            }
        case "geom":
            var out = ""
            if let c = NSApp.windows.compactMap({ $0.windowController as? ProjectWindowController }).first, let d = c.current.activeDocument {
                let tv = d.editor.textView
                let sv = tv.enclosingScrollView!
                out += "tv frame=\(tv.frame) bounds=\(tv.bounds) visible=\(tv.visibleRect) hidden=\(tv.isHiddenOrHasHiddenAncestor) alpha=\(tv.alphaValue)\n"
                out += "tv layer=\(String(describing: tv.layer)) wantsLayer=\(tv.wantsLayer) drawsBg=\(tv.drawsBackground) bg=\(tv.backgroundColor) textColor=\(String(describing: tv.textColor))\n"
                out += "clip bounds=\(sv.contentView.bounds) frame=\(sv.contentView.frame) insets=\(sv.contentInsets) autoInsets=\(sv.automaticallyAdjustsContentInsets)\n"
                out += "sv frame=\(sv.frame) docVisible=\(sv.documentVisibleRect)\n"
                if let lm = tv.layoutManager, let tc = tv.textContainer {
                    out += "container size=\(tc.size) usedRect=\(lm.usedRect(for: tc)) glyphs=\(lm.numberOfGlyphs) len=\(tv.string.count) origin=\(tv.textContainerOrigin)\n"
                    let fr = lm.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
                    out += "first fragment=\(fr)\n"
                    var ns: [String] = []
                    for gi in 0..<min(5, lm.numberOfGlyphs) { ns.append("\(lm.cgGlyph(at: gi))") }
                    out += "first glyphs=\(ns) font=\(String(describing: tv.font))\n"
                    if let ts = tv.textStorage, ts.length > 0 { out += "attrs0=\(ts.attributes(at: 0, effectiveRange: nil))\n" }
                }
                var v: NSView? = tv
                while let x = v {
                    out += "UP \(type(of: x)) frame=\(x.frame) alpha=\(x.alphaValue) hidden=\(x.isHidden) layerOpacity=\(x.layer?.opacity ?? -1) layerHidden=\(x.layer?.isHidden ?? false) mask=\(x.layer?.mask != nil) opaque=\(x.isOpaque) wants=\(x.wantsLayer) clips=\(x.clipsToBounds) policy=\(x.layerContentsRedrawPolicy.rawValue)\n"
                    v = x.superview
                }
                func walk2(_ x: NSView, _ depth: Int) {
                    guard depth < 5 else { return }
                    out += "TREE " + String(repeating: "  ", count: depth) + "\(type(of: x)) frame=\(x.frame) hidden=\(x.isHidden) opaque=\(x.isOpaque) layerBG=\(x.layer?.backgroundColor != nil) zpos=\(x.layer?.zPosition ?? 0)\n"
                    x.subviews.forEach { walk2($0, depth + 1) }
                }
                walk2(d.editor, 0)
                var lv: NSView? = tv
                while let x = lv, !(x is EditorArea) {
                    out += "LAYER \(type(of: x)) layerFrame=\(String(describing: x.layer?.frame)) bounds=\(String(describing: x.layer?.bounds)) superIsParentLayer=\(x.layer?.superlayer === x.superview?.layer) sublayers=\(x.layer?.sublayers?.count ?? 0) masks=\(x.layer?.masksToBounds ?? false) hidden=\(x.layer?.isHidden ?? false) opacity=\(x.layer?.opacity ?? -1)\n"
                    lv = x.superview
                }
                let tabArea = c.editorArea
                func walk(_ v: NSView, _ depth: Int) { if depth < 4 { out += String(repeating: " ", count: depth) + "\(type(of: v)) \(v.frame) hidden=\(v.isHidden)\n"; v.subviews.forEach { walk($0, depth + 1) } } }
                walk(tabArea, 0)
            }
            try? out.write(to: dir.appendingPathComponent("geom.txt"), atomically: true, encoding: .utf8)
        case "action":
            // Route to the project window even when it isn't key (app in background during automation).
            let target = NSApp.keyWindow?.windowController ?? NSApp.windows.compactMap({ $0.windowController as? ProjectWindowController }).first
            if let t = target, t.responds(to: Selector(arg)) { NSApp.sendAction(Selector(arg), to: t, from: nil) }
            else { NSApp.sendAction(Selector(arg), to: nil, from: nil) }
        case "open":
            if let c = NSApp.keyWindow?.windowController as? ProjectWindowController ?? NSApp.windows.compactMap({ $0.windowController as? ProjectWindowController }).first {
                c.openFile(arg)
            }
        case "type":
            if let tv = NSApp.keyWindow?.firstResponder as? NSTextView {
                tv.insertText(arg.replacingOccurrences(of: "\\n", with: "\n"), replacementRange: NSRange(location: NSNotFound, length: 0))
            }
        case "key": key(arg)
        case "click":
            func button(in v: NSView) -> NSButton? {
                if let b = v as? NSButton, !b.isHiddenOrHasHiddenAncestor, b.title == arg || b.accessibilityLabel() == arg { return b }
                return v.subviews.lazy.compactMap { button(in: $0) }.first
            }
            NSApp.windows.lazy.filter(\.isVisible).compactMap { $0.contentView.flatMap { button(in: $0) } }.first?.performClick(nil)
        case "select":
            // select <offset> [length]
            let nums = arg.split(separator: " ").compactMap { Int($0) }
            if let tv = NSApp.keyWindow?.firstResponder as? NSTextView, let o = nums.first {
                tv.setSelectedRange(NSRange(location: o, length: nums.count > 1 ? nums[1] : 0))
            }
        case "eval-state": dumpState(name: arg)
        case "quit": NSApp.terminate(nil)
        case "agents":
            NSApp.windows.compactMap({ $0.windowController as? ProjectWindowController }).first?.runAgentsAutomation(arg, dir: dir)
        case "review":
            if let c = NSApp.windows.compactMap({ $0.windowController as? ProjectWindowController }).first {
                switch arg {
                case "open": c.showTool(.review)
                case "run": c.reviewPanel?.runReviewForAutomation()
                case "dump":
                    try? (c.reviewPanel?.automationState() ?? "no review panel")
                        .write(to: dir.appendingPathComponent("review.txt"), atomically: true, encoding: .utf8)
                default: break
                }
            }
        case "db":
            if let c = NSApp.windows.compactMap({ $0.windowController as? ProjectWindowController }).first,
               let panel = c.databasePanel, let id = panel.connectionIDs.first {
                panel.openConsole(connection: id, database: nil, sql: arg, run: true)
            }
        case "db-table":
            // db-table <database>.<table>
            let names = arg.split(separator: ".").map(String.init)
            if names.count == 2, let c = NSApp.windows.compactMap({ $0.windowController as? ProjectWindowController }).first,
               let panel = c.databasePanel, let id = panel.connectionIDs.first {
                panel.openTable(connection: id, database: names[0], table: names[1])
            }
        case "appearance":
            NSApp.appearance = NSAppearance(named: arg == "light" ? .aqua : .darkAqua)
        case "stale-colors":
            // After `appearance`: what still wears a colour of the other theme.
            NSApp.windows.filter(\.isVisible).forEach { $0.display() }   // a covered window has not taken the change yet
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            try? StaleColours.report().write(to: dir.appendingPathComponent("\(arg.isEmpty ? "stale" : arg).txt"), atomically: true, encoding: .utf8)
        case "left":
            if let c = NSApp.windows.compactMap({ $0.windowController as? ProjectWindowController }).first, let t = StatusBar.Tool(rawValue: arg) { c.showTool(t) }
        case "settings":
            // settings [category], e.g. `settings Editor`
            if let destination = SettingsDestination(rawValue: arg), let app = NSApp.delegate as? AppDelegate {
                app.showSettings(at: destination)
            } else {
                NSApp.sendAction(#selector(AppDelegate.showSettings(_:)), to: nil, from: nil)
            }
        case "tool":
            if let c = NSApp.windows.compactMap({ $0.windowController as? ProjectWindowController }).first {
                c.setBottomTool(StatusBar.Tool(rawValue: arg))
            }
        case "db-new":
            NSApp.windows.compactMap({ $0.windowController as? ProjectWindowController }).first?.databasePanel?.newDataSource()
        case "worktree":
            NSApp.windows.compactMap({ $0.windowController as? ProjectWindowController }).first?.switchToWorktree(path: canonicalPath(arg))
        case "texts":
            var out = ""
            func walk(_ v: NSView) {
                if let t = v as? NSTextField, !t.stringValue.isEmpty, !t.isHiddenOrHasHiddenAncestor { out += "[\(t.frame.width)x\(t.frame.height)] \(t.stringValue)\n" }
                if let b = v as? NSButton, !b.title.isEmpty, !b.isHiddenOrHasHiddenAncestor {
                    let font = b.attributedTitle.length > 0 ? b.attributedTitle.attribute(.font, at: 0, effectiveRange: nil) as? NSFont : b.font
                    out += "[\(b.frame.width)x\(b.frame.height)] button \(b.title) (\(font?.fontName ?? "-") \(font?.pointSize ?? 0))\n"
                }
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
            // Bitmap (layer composite) like the real screen. PDF rendering hid on-screen-only bugs.
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name)-\(i).png"))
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
                out += "  rightSplit=\(c.rightSplit.frame) sub=\(c.rightSplit.arrangedSubviews.map { $0.frame }) hidden=\(c.bottomDock.isHidden)\n"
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

/// Finds views that kept a colour of the other theme after the appearance changed.
@MainActor enum StaleColours {
    static func report() -> String {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSApp.windows.filter(\.isVisible).compactMap(\.contentView)
            .flatMap { find(in: $0, now: ThemeRegistry.shared.resolvedTheme(dark: dark).chromeTheme, other: ThemeRegistry.shared.resolvedTheme(dark: !dark).chromeTheme) }
            .joined(separator: "\n")
    }

    static func find(in root: NSView, now: ChromeTheme, other: ChromeTheme) -> [String] {
        func colours(_ t: ChromeTheme) -> [String: String] {
            Dictionary(Mirror(reflecting: t).children.compactMap { child in (child.value as? NSColor).flatMap(key).map { ($0, child.label ?? "") } },
                       uniquingKeysWith: { a, _ in a })
        }
        let current = colours(now), stale = colours(other).filter { current[$0.key] == nil }
        var found: [String] = []
        func walk(_ v: NSView) {
            guard !v.isHidden else { return }   // told about the change when it shows
            func check(_ c: NSColor?, _ what: String) {
                var resolved: String?
                v.effectiveAppearance.performAsCurrentDrawingAppearance { resolved = c.flatMap(key) }
                if let resolved, let name = stale[resolved] { found.append("\(owner(v)): \(what) = old \(name)") }
            }
            func check(_ s: NSAttributedString?, _ what: String) {
                guard let s, s.length > 0 else { return }
                s.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: s.length)) { c, r, _ in
                    check(c as? NSColor, "\(what) “\((s.string as NSString).substring(with: r).prefix(30))”")
                }
            }
            if let f = v as? NSTextField {
                check(f.attributedStringValue, "text")
                if f.attributedStringValue.length == 0 { check(f.textColor, "text colour") }
                check(f.placeholderAttributedString, "placeholder")
            }
            if let b = v as? NSButton { check(b.attributedTitle, "title"); check(b.contentTintColor, "tint") }
            if let i = v as? NSImageView { check(i.contentTintColor, "tint") }
            if let t = v as? NSTextView { check(t.textStorage, "text"); check(t.backgroundColor, "background") }
            if let l = v.layer {
                check(l.backgroundColor.flatMap { NSColor(cgColor: $0) }, "layer background")
                if l.borderWidth > 0 { check(l.borderColor.flatMap { NSColor(cgColor: $0) }, "layer border") }
            }
            v.subviews.forEach(walk)
        }
        walk(root)
        return found
    }

    /// The view and the nearest view of the app's own around it.
    private static func owner(_ v: NSView) -> String {
        var up = v.superview
        while let u = up, NSStringFromClass(type(of: u)).hasPrefix("NS") || NSStringFromClass(type(of: u)).hasPrefix("_NS") { up = u.superview }
        return "\(type(of: v)) in \(up.map { "\(type(of: $0))" } ?? "-")"
    }

    private static func key(_ c: NSColor) -> String? {
        guard let c = c.usingColorSpace(.sRGB), c.alphaComponent > 0.05 else { return nil }
        return String(format: "%.0f,%.0f,%.0f,%.2f", c.redComponent * 255, c.greenComponent * 255, c.blueComponent * 255, c.alphaComponent)
    }
}
