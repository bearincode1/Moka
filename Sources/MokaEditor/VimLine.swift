import AppKit
import MokaCore

/// The line under the text where `:`, `/` and `?` are typed, and where Vim's messages show.
final class VimLine: NSView, NSTextFieldDelegate {
    let sign = NSTextField(labelWithString: ""), field = NSTextField(string: "")
    var onChange: ((String) -> Void)?, onEnd: ((_ text: String?, _ left: Bool) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for v in [sign, field] { v.translatesAutoresizingMaskIntoConstraints = false; v.font = UI.Font.monoUI(12); addSubview(v) }
        field.isBordered = false; field.drawsBackground = false; field.focusRingType = .none
        field.usesSingleLineMode = true; field.cell?.isScrollable = true
        field.delegate = self
        field.setAccessibilityLabel("Vim command")
        sign.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            sign.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), sign.centerYAnchor.constraint(equalTo: centerYAnchor),
            sign.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            field.leadingAnchor.constraint(equalTo: sign.trailingAnchor), field.centerYAnchor.constraint(equalTo: centerYAnchor),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func style(_ theme: EditorTheme) {
        layer?.backgroundColor = (theme.background.blended(withFraction: 0.07, of: theme.foreground) ?? theme.background).cgColor
        sign.textColor = theme.foreground; field.textColor = theme.foreground
    }

    func controlTextDidChange(_ n: Notification) { onChange?(field.stringValue) }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): end(field.stringValue)
        case #selector(NSResponder.cancelOperation(_:)): end(nil)
        case #selector(NSResponder.deleteBackward(_:)) where field.stringValue.isEmpty: end(nil)
        default: return false
        }
        return true
    }
    /// A click elsewhere gives it up.
    func controlTextDidEndEditing(_ n: Notification) { end(nil, left: true) }
    private func end(_ text: String?, left: Bool = false) { let done = onEnd; onEnd = nil; done?(text, left) }
}

extension CodeEditorView {
    /// Shows what is typed after `:` `/` `?` and gives it to Vim, which has the keys again then.
    func askVim(_ sign: String, initial: String) {
        guard let vim, let window else { return }
        let line = madeVimLine()
        line.style(theme)
        line.isHidden = false; line.field.isHidden = false
        line.sign.stringValue = sign; line.field.stringValue = initial
        line.onChange = sign == ":" ? nil : { [weak vim] in vim?.preview($0, forward: sign == "/") }
        line.onEnd = { [weak self, weak line] text, left in
            guard let self else { return }
            // Before the command: what it asks of the app is about the editor with the focus. And before the line hides,
            // which would leave the keys with nobody.
            if !left { self.window?.makeFirstResponder(self.editorTextView) }
            line?.isHidden = true
            self.vim?.answer(text)
        }
        window.makeFirstResponder(line.field)
        line.field.currentEditor()?.selectedRange = NSRange(location: (initial as NSString).length, length: 0)
    }

    func showVimMessage(_ text: String?) {
        guard let text else { if let line = vimLine, line.onEnd == nil { line.isHidden = true }; return }
        let line = madeVimLine()
        line.style(theme)
        line.field.isHidden = true
        line.sign.stringValue = text
        line.isHidden = false
    }

    private func madeVimLine() -> VimLine {
        if let vimLine { return vimLine }
        let line = VimLine()
        vimLine = line
        line.translatesAutoresizingMaskIntoConstraints = false
        addSubview(line)
        NSLayoutConstraint.activate([line.leadingAnchor.constraint(equalTo: leadingAnchor), line.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     line.bottomAnchor.constraint(equalTo: bottomAnchor)])
        return line
    }

    /// "NORMAL", "INSERT", "VISUAL  2d"…; nil without Vim keys.
    public var vimStatus: String? { vim?.status }
}
