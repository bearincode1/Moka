import AppKit
import MokaCore

private final class SignaturePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The parameters of the call being written, in a card above it with the current one marked. It opens with the call's
/// "(" or a ",", or when asked for (⌘P), and follows the caret until it leaves the call or Escape closes it.
final class SignatureController {
    unowned let editor: CodeEditorView
    private var panel: SignaturePanel?
    private let label = NSTextField(wrappingLabelWithString: "")
    private var pending: DispatchWorkItem?
    private var ticket = 0
    private var lastLength = 0
    /// Where the call starts, or the caret: what the card sits over.
    private var anchor = 0

    init(editor: CodeEditorView) { self.editor = editor }

    var isVisible: Bool { panel?.isVisible == true }
    /// Room the card takes above its line, for the completion list when that has to open upwards too.
    var height: CGFloat { isVisible ? (panel?.frame.height ?? 0) + Self.gap : 0 }
    private static let gap: CGFloat = 4
    private static let maxWidth: CGFloat = 640

    // MARK: When

    func textChanged() {
        let length = editor.storage.length, grew = length > lastLength
        lastLength = length
        if isVisible { ask(after: 0.05); return }
        guard grew, editor.isFocused, editor.delegate != nil else { return }
        // "(" also writes its ")", and the caret only goes between them after this: look once the edit is over.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isVisible, self.editor.extraSelections.isEmpty else { return }
            let caret = self.editor.editorTextView.selectedRange()
            guard caret.length == 0, caret.location > 0, caret.location <= self.editor.ns.length,
                  [40, 44].contains(self.editor.ns.character(at: caret.location - 1)) else { return }   // ( ,
            self.ask(after: 0.05)
        }
    }

    func selectionChanged() { if isVisible { ask(after: 0.05) } }

    private func ask(after delay: TimeInterval) {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.request(explicit: false) }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func request(explicit: Bool) {
        pending?.cancel()
        guard let delegate = editor.delegate else { return }
        let caret = editor.editorTextView.selectedRange().location
        ticket += 1
        let mine = ticket, revision = editor.revision
        delegate.editor(editor, signatureHelpAt: caret) { [weak self] help in
            guard let self, mine == self.ticket else { return }
            // Typed on, or an import came in above: the answer is for another place.
            guard self.editor.revision == revision, self.editor.editorTextView.selectedRange().location == caret else {
                self.request(explicit: explicit)
                return
            }
            if let help { self.show(help, at: caret) } else {
                self.dismiss()
                if explicit { NSSound.beep() }
            }
        }
    }

    func dismiss() {
        pending?.cancel()
        ticket += 1
        guard let panel, panel.isVisible else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    func handleKey(_ event: NSEvent) -> Bool {
        guard isVisible, event.keyCode == 53,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return false }
        dismiss()
        return true
    }

    // MARK: Card

    private func show(_ help: SignatureHelp, at caret: Int) {
        guard editor.window != nil else { return }
        if panel == nil { build() }
        anchor = Self.callStart(in: editor.ns, at: caret) ?? caret
        label.attributedStringValue = Self.render(help, theme: editor.theme)
        place()
    }

    private func build() {
        let p = SignaturePanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 30), styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: true)
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true; p.ignoresMouseEvents = true; p.level = .floating
        let card = FloatingCard()
        card.addSubview(label)
        p.contentView = card
        label.isSelectable = false
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        panel = p
    }

    /// Over the call, or under its line when there is no room; closed when the line is scrolled away.
    func place() {
        guard let panel, let window = editor.window else { return }
        let place = editor.editorTextView.firstRect(forCharacterRange: NSRange(location: min(anchor, editor.storage.length), length: 0), actualRange: nil)
        let shown = window.convertToScreen(editor.scrollView.convert(editor.scrollView.bounds, to: nil))
        guard place.midY >= shown.minY, place.midY <= shown.maxY else { dismiss(); return }
        var size = label.sizeThatFits(NSSize(width: Self.maxWidth, height: 10_000))
        size = NSSize(width: min(Self.maxWidth, ceil(size.width)), height: ceil(size.height))
        label.frame = NSRect(x: 12, y: 7, width: size.width, height: size.height)
        let total = NSSize(width: size.width + 24, height: size.height + 14)
        let screen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        var origin = NSPoint(x: place.minX - 12, y: place.maxY + Self.gap)
        if origin.y + total.height > screen.maxY { origin.y = place.minY - total.height - Self.gap }
        origin.x = min(max(screen.minX, max(shown.minX, origin.x)), screen.maxX - total.width)
        panel.setFrame(NSRect(origin: origin, size: total), display: true)
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    func scrolled() { if isVisible { place() } }

    /// One line per overload, the one in use first and its current parameter in bold.
    static func render(_ help: SignatureHelp, theme: EditorTheme) -> NSAttributedString {
        let plain = UI.Font.monoUI(12), bold = UI.Font.monoUI(12, .bold)
        let quiet = theme.foreground.withAlphaComponent(0.62)
        let ordered = [help.signatures[help.active]] + help.signatures.enumerated().filter { $0.offset != help.active }.map(\.element)
        let out = NSMutableAttributedString()
        for (i, s) in ordered.prefix(5).enumerated() {
            if i > 0 { out.append(NSAttributedString(string: "\n", attributes: [.font: plain])) }
            if s.parameters.isEmpty, s.label.filter({ !$0.isWhitespace }) == "()" {
                out.append(NSAttributedString(string: "No parameters", attributes: [.font: UI.Font.ui(12), .foregroundColor: quiet]))
                continue
            }
            let line = NSMutableAttributedString(string: s.label, attributes: [.font: plain, .foregroundColor: quiet])
            if let active = s.activeParameter, i == 0 {
                line.addAttributes([.font: bold, .foregroundColor: theme.foreground], range: s.parameters[active])
            }
            out.append(line)
        }
        if ordered.count > 5 {
            out.append(NSAttributedString(string: "\n\(ordered.count - 5) more", attributes: [.font: UI.Font.ui(11), .foregroundColor: quiet]))
        }
        return out
    }

    /// The "(" of the call around `caret`: back over whole brackets and strings, no further than its statement.
    static func callStart(in text: NSString, at caret: Int) -> Int? {
        var depth = 0
        var i = min(caret, text.length) - 1
        let stop = max(0, i - 4_000)
        while i >= stop {
            let c = text.character(at: i)
            switch c {
            case 41, 93, 125: depth += 1                       // ) ] }
            case 40: if depth == 0 { return i }; depth -= 1    // (
            case 91, 123: if depth == 0 { return nil }; depth -= 1   // [ {
            case 59: if depth == 0 { return nil }              // ;
            case 34, 39, 96:                                   // a string: to where it opens on this line
                var k = i - 1
                while k >= stop, text.character(at: k) != c, text.character(at: k) != 10 { k -= 1 }
                if k >= stop, text.character(at: k) == c { i = k }
            default: break
            }
            i -= 1
        }
        return nil
    }

    // MARK: Tests

    var boldForTesting: [String] {
        let s = label.attributedStringValue
        var out: [String] = []
        s.enumerateAttribute(.font, in: NSRange(location: 0, length: s.length)) { font, r, _ in
            if (font as? NSFont) == UI.Font.monoUI(12, .bold) { out.append((s.string as NSString).substring(with: r)) }
        }
        return out
    }
    var viewForTesting: NSView? { panel?.contentView }
}
