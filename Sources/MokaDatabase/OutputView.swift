import AppKit
import MokaCore

/// The console's Output tab: a read-only, selectable timeline (`HH:mm:ss`, severity icon, text) of an `OutputLog`.
/// Follows the newest line unless the user scrolled up; a click on a statement line reports its SQL.
@MainActor
final class OutputView: ThemedView {
    private let scroll = NSScrollView()
    private let textView = OutputTextView()
    private lazy var clearButton = FolioButton(title: "Clear", style: .secondary, compact: true, target: self, action: #selector(clearTapped))
    private let strip = ThemedView()
    /// Length in the text view's string of each shown entry's line, for hit-testing clicks.
    private var lineLengths: [Int] = []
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

    var entryCountForTesting: Int { lineLengths.count }
    var stringForTesting: String { textView.string }
    var clearButtonForTesting: NSButton { clearButton }
    /// Simulates a click on entry `i`.
    func clickEntryForTesting(_ i: Int) {
        guard lineLengths.indices.contains(i) else { return }
        clicked(characterIndex: lineLengths.prefix(i).reduce(0, +))
    }

    private var isAtBottom: Bool {
        let clip = scroll.contentView
        return clip.bounds.maxY >= textView.frame.height - 4
    }

    /// What is shown: `shownTotal` is the log's `total` after the last shown entry, `shownGeneration` its `generation`.
    private var shownTotal = 0
    private var shownGeneration = -1
    /// The log changed while the view was hidden: rebuild once when it is shown again.
    private var dirty = false

    override func viewDidUnhide() {
        super.viewDidUnhide()
        if dirty, let log { reload(log) }
    }

    /// Brings the text up to date with `log`: appends only the new entries, drops lines the log trimmed, and (while hidden)
    /// waits until the view is shown. Clearing the log rebuilds from scratch.
    func reload(_ log: OutputLog) {
        self.log = log
        if isHiddenOrHasHiddenAncestor { dirty = true; return }
        dirty = false
        guard let storage = textView.textStorage else { return }
        let follow = isAtBottom
        let font = UI.Font.mono(UI.Font.body)
        if log.generation != shownGeneration || log.total < shownTotal {
            storage.setAttributedString(NSAttributedString())
            lineLengths = []; statements = []
            shownTotal = 0
            shownGeneration = log.generation
        }
        // Lines the log no longer holds (it keeps the last `entries.count` of `total`).
        let firstHeld = log.total - log.entries.count
        let shownFirst = shownTotal - lineLengths.count
        let drop = min(lineLengths.count, max(0, firstHeld - shownFirst))
        if drop > 0 {
            storage.deleteCharacters(in: NSRange(location: 0, length: lineLengths.prefix(drop).reduce(0, +)))
            lineLengths.removeFirst(drop); statements.removeFirst(drop)
        }
        let newFrom = max(0, shownTotal - firstHeld)
        if newFrom < log.entries.count {
            let out = NSMutableAttributedString()
            for e in log.entries[newFrom...] {
                let start = out.length
                out.append(line(for: e, font: font))
                lineLengths.append(out.length - start)
                statements.append(e.statementSQL)
            }
            storage.append(out)
        }
        shownTotal = log.total
        if follow { textView.scrollToEndOfDocument(nil) }
    }

    private func line(for e: OutputEntry, font: NSFont) -> NSAttributedString {
        let out = NSMutableAttributedString()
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
        return out
    }

    private func clicked(characterIndex idx: Int) {
        var start = 0
        for (i, len) in lineLengths.enumerated() {
            if idx < start + len { if let sql = statements[i] { onSelectStatement?(sql) }; return }
            start += len
        }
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
