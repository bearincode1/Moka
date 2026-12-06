import AppKit
import IDEmCore

private final class HoverPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class HoverController {
    unowned let editor: CodeEditorView
    private var work: DispatchWorkItem?
    private var panel: HoverPanel?
    private let label = NSTextField(wrappingLabelWithString: "")
    private var ticket = 0

    init(editor: CodeEditorView) { self.editor = editor }

    func mouseMoved(to pt: NSPoint, in view: NSView, offset: Int?) {
        mouseMovedAway()
        guard let offset else { return }
        let my = ticket
        let w = DispatchWorkItem { [weak self, weak view] in
            guard let self, let view, my == self.ticket else { return }
            self.fire(offset: offset, point: pt, in: view)
        }
        work = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w)
    }

    func mouseMovedAway() {
        work?.cancel()
        ticket += 1
        hide()
    }

    func hide() {
        if let p = panel, p.isVisible {
            p.parent?.removeChildWindow(p)
            p.orderOut(nil)
        }
    }

    private func fire(offset: Int, point: NSPoint, in view: NSView) {
        let diags = editor.diagItems.filter { offset >= $0.range.location && offset < NSMaxRange($0.range) }.map(\.diag)
        let my = ticket
        let show: (String?) -> Void = { [weak self, weak view] info in
            guard let self, let view, my == self.ticket else { return }
            self.show(diagnostics: diags, info: info, at: point, in: view)
        }
        if let d = editor.delegate {
            d.editor(editor, hoverAt: offset) { info in DispatchQueue.main.async { show(info) } }
        } else {
            show(nil)
        }
    }

    private func show(diagnostics: [Diagnostic], info: String?, at pt: NSPoint, in view: NSView) {
        let out = NSMutableAttributedString()
        let theme = editor.theme
        let base = NSFont.systemFont(ofSize: 12) // font-sweep: allow editor module
        let mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular) // font-sweep: allow editor module
        let fg = theme.foreground
        for d in diagnostics {
            let c: NSColor
            switch d.severity {
            case .error: c = theme.errorColor
            case .warning: c = theme.warningColor
            default: c = theme.infoColor
            }
            out.append(NSAttributedString(string: "\u{25CF} ", attributes: [.foregroundColor: c, .font: base]))
            var msg = d.message
            if let s = d.source { msg += "  (\(s))" }
            out.append(NSAttributedString(string: msg + "\n", attributes: [.foregroundColor: fg, .font: base]))
        }
        if let info, !info.isEmpty {
            out.append(Self.render(info, base: base, mono: mono, color: fg))
        }
        if out.length == 0 { return }
        while out.string.hasSuffix("\n") { out.deleteCharacters(in: NSRange(location: out.length - 1, length: 1)) }
        guard let win = view.window else { return }
        if panel == nil {
            let p = HoverPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 40), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
            p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true; p.ignoresMouseEvents = true; p.level = .floating
            let box = NSView()
            box.wantsLayer = true
            box.layer?.cornerRadius = 5
            box.layer?.borderWidth = 0.5
            box.addSubview(label)
            p.contentView = box
            label.isSelectable = false
            label.maximumNumberOfLines = 0
            label.lineBreakMode = .byWordWrapping
            panel = p
        }
        guard let panel, let box = panel.contentView else { return }
        box.layer?.backgroundColor = (theme.isDark ? NSColor(srgbRed: 0.24, green: 0.25, blue: 0.26, alpha: 1) : NSColor(srgbRed: 0.97, green: 0.97, blue: 0.97, alpha: 1)).cgColor
        box.layer?.borderColor = NSColor.separatorColor.cgColor
        label.attributedStringValue = out
        label.preferredMaxLayoutWidth = 520
        var size = label.sizeThatFits(NSSize(width: 520, height: 10000))
        size.width = min(520, ceil(size.width)); size.height = ceil(size.height)
        label.frame = NSRect(x: 8, y: 6, width: size.width, height: size.height)
        let total = NSSize(width: size.width + 16, height: size.height + 12)
        let screenPt = win.convertPoint(toScreen: view.convert(pt, to: nil))
        var origin = NSPoint(x: screenPt.x + 8, y: screenPt.y - total.height - 18)
        let vf = win.screen?.visibleFrame ?? .zero
        if origin.y < vf.minY { origin.y = screenPt.y + 20 }
        origin.x = min(origin.x, vf.maxX - total.width)
        panel.setFrame(NSRect(origin: origin, size: total), display: true)
        if panel.parent == nil { win.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    /// Light markdown to attributed text: strips fences and emphasis markers, monospaces code.
    static func render(_ md: String, base: NSFont, mono: NSFont, color: NSColor) -> NSAttributedString {
        let out = NSMutableAttributedString()
        var inFence = false
        for raw in md.components(separatedBy: "\n") {
            let line = raw
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { inFence.toggle(); continue }
            if inFence {
                out.append(NSAttributedString(string: line + "\n", attributes: [.font: mono, .foregroundColor: color]))
                continue
            }
            var t = line
            while t.hasPrefix("#") { t.removeFirst() }
            t = t.trimmingCharacters(in: .whitespaces)
            t = t.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
            let parts = t.components(separatedBy: "`")
            for (i, part) in parts.enumerated() where !part.isEmpty {
                out.append(NSAttributedString(string: part, attributes: [.font: i % 2 == 1 ? mono : base, .foregroundColor: color]))
            }
            out.append(NSAttributedString(string: "\n", attributes: [.font: base]))
        }
        return out
    }
}
