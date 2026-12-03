import AppKit
import IDEmCore

/// Compact unified hunks for a file disclosure. Long patches scroll within the preview.
@MainActor public final class InlinePatchView: NSScrollView {
    public init(left: String, right: String, fontSize: CGFloat) {
        super.init(frame: .zero)
        let a = DiffAligner.splitLines(left), b = DiffAligner.splitLines(right)
        let patch = NSMutableAttributedString()
        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        var rows = 0
        func line(_ value: String, _ ink: NSColor) {
            patch.append(NSAttributedString(string: (rows == 0 ? "" : "\n") + value, attributes: [.font: font, .foregroundColor: ink]))
            rows += 1
        }
        var end = 0
        for h in DiffAligner.hunks(old: a, new: b) {
            let start = max(end, h.oldStart - 2)
            if start > end { line("    ⋯", .tertiaryLabelColor) }
            for i in start..<h.oldStart { line("\(i + 1)    \(a[i])", .secondaryLabelColor) }
            for i in h.oldStart..<(h.oldStart + h.oldCount) { line("\(i + 1)  − \(a[i])", UI.Status.danger) }
            for i in h.newStart..<(h.newStart + h.newCount) { line("\(i + 1)  + \(b[i])", UI.Status.success) }
            end = h.oldStart + h.oldCount
        }
        if rows == 0 { line("No text differences", .secondaryLabelColor) }
        let text = NSTextView()
        text.isEditable = false; text.isSelectable = true; text.drawsBackground = false
        text.isHorizontallyResizable = true; text.isVerticallyResizable = true
        text.textContainer?.widthTracksTextView = false
        text.textContainer?.containerSize = NSSize(width: 1e7, height: 1e7)
        text.textContainerInset = NSSize(width: 9, height: 7)
        text.textStorage?.setAttributedString(patch)
        text.sizeToFit()
        documentView = text; hasVerticalScroller = true; hasHorizontalScroller = true; autohidesScrollers = true
        drawsBackground = true; backgroundColor = UI.dynamic { $0.editor }
        heightAnchor.constraint(equalToConstant: min(320, CGFloat(rows) * ceil(font.ascender - font.descender + font.leading + 1) + 22)).isActive = true
    }
    public required init?(coder: NSCoder) { fatalError() }
}
