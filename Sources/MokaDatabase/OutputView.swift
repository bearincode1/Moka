import AppKit
import MokaCore

/// The console's Output tab: a read-only, selectable timeline (`HH:mm:ss`, severity icon, text) of an `OutputLog`.
/// Follows the newest line unless the user scrolled up; a click on a statement line reports its SQL.
@MainActor
final class OutputView: ThemedView {
    private let scroll = NSScrollView()
    private let textView = OutputTextView()
    private lazy var clearButton = FlatButton(title: "Clear", style: .secondary, size: .small, target: self, action: #selector(clearTapped))
    private let strip = ThemedView()
    /// Line ranges (in the text view's string) of each shown entry, for hit-testing clicks.
    private var lineRanges: [NSRange] = []
    private var statements: [String?] = []
    private weak var log: OutputLog?

    /// A click on a statement line (the SQL of that statement).
    var onSelectStatement: ((String) -> Void)?
    /// The Clear button was pressed (the owner clears its log and reloads).
    var onClear: (() -> Void)?

    static let timeFormat: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = { $0.editor }
        strip.bottomBorder = true
        strip.translatesAutoresizingMaskIntoConstraints = false
        clearButton.toolTip = "Clear output"
        strip.addSubview(clearButton)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = textView
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 8, height: 6)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.onClick = { [weak self] idx in self?.clicked(characterIndex: idx) }
        addSubview(strip); addSubview(scroll)
        NSLayoutConstraint.activate([
            strip.topAnchor.constraint(equalTo: topAnchor), strip.leadingAnchor.constraint(equalTo: leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: trailingAnchor), strip.heightAnchor.constraint(equalToConstant: UI.Control.header),
            clearButton.trailingAnchor.constraint(equalTo: strip.trailingAnchor, constant: -UI.Space.s),
            clearButton.centerYAnchor.constraint(equalTo: strip.centerYAnchor),
            scroll.topAnchor.constraint(equalTo: strip.bottomAnchor), scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func clearTapped() { onClear?() }

    var entryCountForTesting: Int { lineRanges.count }
    var stringForTesting: String { textView.string }
    var clearButtonForTesting: NSButton { clearButton }
    /// Simulates a click on entry `i`.
    func clickEntryForTesting(_ i: Int) {
        guard lineRanges.indices.contains(i) else { return }
        clicked(characterIndex: lineRanges[i].location)
    }

    private var isAtBottom: Bool {
        let clip = scroll.contentView
        return clip.bounds.maxY >= textView.frame.height - 4
    }

    func reload(_ log: OutputLog) {
        self.log = log
        let follow = isAtBottom
        let out = NSMutableAttributedString()
        lineRanges = []; statements = []
        let font = UI.Font.mono(UI.Font.body)
        for e in log.entries {
            let start = out.length
            let colour: NSColor
            let symbol: String
            switch e.severity {
            case .info: colour = DBChrome.secondary; symbol = "info.circle"
            case .warning: colour = UI.Status.warning; symbol = "exclamationmark.triangle"
            case .error: colour = UI.Status.danger; symbol = "xmark.octagon"
            }
            out.append(NSAttributedString(string: Self.timeFormat.string(from: e.date) + "  ", attributes: [.font: font, .foregroundColor: DBChrome.secondary]))
            let att = NSTextAttachment()
            if let img = DBChrome.coloredSymbol(symbol, colour, tip: e.severity == .info ? "info" : e.severity == .warning ? "warning" : "error", pointSize: UI.Font.body) {
                att.image = img
                att.bounds = NSRect(x: 0, y: -2, width: 13, height: 13)
            }
            out.append(NSAttributedString(attachment: att))
            let textColour: NSColor = e.severity == .info ? ChromeTheme.current(for: self).text : colour
            out.append(NSAttributedString(string: "  " + e.text + "\n", attributes: [.font: font, .foregroundColor: textColour]))
            lineRanges.append(NSRange(location: start, length: out.length - start))
            statements.append(e.statementSQL)
        }
        textView.textStorage?.setAttributedString(out)
        if follow { textView.scrollToEndOfDocument(nil) }
    }

    private func clicked(characterIndex idx: Int) {
        guard let i = lineRanges.firstIndex(where: { NSLocationInRange(idx, $0) }), let sql = statements[i] else { return }
        onSelectStatement?(sql)
    }
}

/// Reports a plain click (no drag selection) with the character index under it.
private final class OutputTextView: NSTextView {
    var onClick: ((Int) -> Void)?

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        guard selectedRange().length == 0 else { return }
        let p = convert(event.locationInWindow, from: nil)
        guard let lm = layoutManager, let tc = textContainer else { return }
        let o = textContainerOrigin
        let idx = lm.characterIndexForGlyph(at: lm.glyphIndex(for: NSPoint(x: p.x - o.x, y: p.y - o.y), in: tc))
        onClick?(idx)
    }
}
