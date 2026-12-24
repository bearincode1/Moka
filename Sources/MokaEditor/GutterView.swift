import AppKit
import MokaCore

/// One line's text in the gutter's annotation column (Git Blame). Lines sharing a `group` are shaded together on
/// hover.
public struct GutterAnnotation: Equatable {
    public var text: String
    public var tooltip: String
    public var group: String
    public init(text: String, tooltip: String, group: String) { self.text = text; self.tooltip = tooltip; self.group = group }
}

/// What a click at a given x in the gutter hits.
enum GutterRegion { case annotation, comment, breakpoint, fold }

/// Line-number gutter, a plain view placed left of the scroll view. (NSRulerView paints over the whole
/// document area on recent macOS, hiding the text, so it is not used.) Draws only visible lines, plus
/// diagnostics dots, git change stripes, breakpoints and fold markers.
final class GutterView: NSView {
    unowned let editor: CodeEditorView
    weak var scrollView: NSScrollView?
    private var widthConstraint: NSLayoutConstraint?
    var ruleThickness: CGFloat = 44 {
        didSet {
            guard abs(ruleThickness - oldValue) > 0.1 else { return }
            widthConstraint?.constant = ruleThickness
            needsDisplay = true
        }
    }
    var severityByLine: [Int: DiagnosticSeverity] = [:]
    var messagesByLine: [Int: [String]] = [:]
    var changes: [LineChange] = []
    var breakpoints: Set<Int> = []
    /// The annotation column, left of everything else. nil hides it; lines without an entry are blank.
    var annotations: [Int: GutterAnnotation]? {
        didSet { hoveredGroup = nil; updateThickness(); needsDisplay = true }
    }
    private(set) var annotationWidth: CGFloat = 0
    private var hoveredGroup: String?
    private var digitWidth: CGFloat = 8
    private var numberFont = UI.Font.monoUI(11)
    private var tipTag: NSView.ToolTipTag = 0

    init(scrollView: NSScrollView, editor: CodeEditorView) {
        self.editor = editor
        self.scrollView = scrollView
        super.init(frame: NSRect(x: 0, y: 0, width: 44, height: 100))
        translatesAutoresizingMaskIntoConstraints = false
        clipsToBounds = true   // half a line's number would show over what is above the editor
        let w = widthAnchor.constraint(equalToConstant: 44)
        w.isActive = true
        widthConstraint = w
    }

    override func draw(_ dirtyRect: NSRect) { drawHashMarksAndLabels(in: dirtyRect) }
    required init(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    func updateFont(_ base: NSFont) {
        numberFont = UI.Font.monoUI(max(9, base.pointSize - 2))
        digitWidth = ("0" as NSString).size(withAttributes: [.font: numberFont]).width
        updateThickness()
    }

    func updateThickness() {
        let digits = max(3, String(editor.lineTable.lineCount).count)
        annotationWidth = annotations == nil ? 0 : ceil(18 * digitWidth) + 8
        let w = ceil(CGFloat(digits) * digitWidth) + 44 + annotationWidth
        if abs(w - ruleThickness) > 0.5 { ruleThickness = w }
        if tipTag != 0 { removeToolTip(tipTag) }
        tipTag = addToolTip(bounds, owner: self, userData: nil)
    }

    override func layout() {
        super.layout()
        if tipTag != 0 { removeToolTip(tipTag) }
        tipTag = addToolTip(bounds, owner: self, userData: nil)
    }

    func drawHashMarksAndLabels(in rect: NSRect) {
        let theme = editor.theme
        theme.gutterBackground.setFill()
        bounds.fill()
        guard let tv = scrollView?.documentView as? NSTextView, let lm = tv.layoutManager, let tc = tv.textContainer else { return }
        let table = editor.lineTable
        let visible = scrollView!.contentView.bounds
        let origin = tv.textContainerOrigin
        let caretLine = table.line(of: tv.selectedRange().location)
        let w = bounds.width - annotationWidth
        let annotationAttrs: [NSAttributedString.Key: Any] = [.font: numberFont, .foregroundColor: theme.gutterText]
        let normal: [NSAttributedString.Key: Any] = [.font: numberFont, .foregroundColor: theme.gutterText]
        let current: [NSAttributedString.Key: Any] = [.font: numberFont, .foregroundColor: theme.gutterCurrentText]

        let marked = editor.markedRange.map { table.line(of: $0.location)...table.line(of: max($0.location, NSMaxRange($0) - 1)) }
        let mark = ChromeTheme.current(for: self).accent.withAlphaComponent(0.7)

        func drawLine(_ line: Int, fragment: NSRect) {
            let y = fragment.minY + origin.y - visible.minY
            let h = fragment.height
            if annotationWidth > 0, let a = annotations?[line] {
                if let g = hoveredGroup, a.group == g {
                    theme.currentLine.setFill()
                    NSRect(x: 0, y: y, width: annotationWidth, height: h).fill()
                }
                let th = (a.text as NSString).size(withAttributes: annotationAttrs).height
                (a.text as NSString).draw(with: NSRect(x: 6, y: y + (h - th) / 2, width: annotationWidth - 10, height: th),
                                          options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: annotationAttrs)
            }
            // Everything else keeps its place relative to the line numbers, right of the annotation column.
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            let shift = NSAffineTransform(); shift.translateX(by: annotationWidth, yBy: 0); shift.concat()
            let s = String(line + 1) as NSString
            let attrs = line == caretLine ? current : normal
            let size = s.size(withAttributes: attrs)
            s.draw(at: NSPoint(x: w - 26 - size.width, y: y + (h - size.height) / 2), withAttributes: attrs)
            drawFoldMarker(line, y: y, h: h, w: w, theme: theme)
            if breakpoints.contains(line) {
                UI.Status.danger.setFill()
                NSBezierPath(ovalIn: NSRect(x: 3, y: y + h / 2 - 5.5, width: 11, height: 11)).fill()
            } else if editor.executionLine == line {
                UI.Status.info.setFill()
                NSBezierPath(ovalIn: NSRect(x: 4, y: y + h / 2 - 4, width: 8, height: 8)).fill()
            }
            if editor.executionLine == line {
                let p = NSBezierPath()
                p.move(to: NSPoint(x: 15, y: y + h / 2 - 4)); p.line(to: NSPoint(x: 21, y: y + h / 2)); p.line(to: NSPoint(x: 15, y: y + h / 2 + 4))
                p.close(); UI.Status.info.setFill(); p.fill()
            }
            if !breakpoints.contains(line), let sev = severityByLine[line] {
                color(for: sev, theme).setFill()
                NSBezierPath(ovalIn: NSRect(x: 4, y: y + h / 2 - 3, width: 6, height: 6)).fill()
            }
            if editor.onCommentRequested != nil, line == caretLine {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UI.Font.ui(13, .bold),
                    .foregroundColor: UI.dynamic { $0.accent }]
                ("+" as NSString).draw(at: NSPoint(x: 4, y: y + (h - 15) / 2), withAttributes: attrs)
            }
            if marked?.contains(line) == true {
                mark.setFill()
                NSRect(x: w - 3, y: y, width: 2, height: h).fill()
            }
            for c in changes where c.kind != .deleted && line >= c.line && line < c.line + c.count {
                (c.kind == .added ? theme.addedColor : theme.modifiedColor).setFill()
                NSRect(x: w - 4, y: y, width: 3, height: h).fill()
                break
            }
            for c in changes where c.kind == .deleted && c.line == line {
                theme.deletedColor.setFill()
                let p = NSBezierPath()
                p.move(to: NSPoint(x: w - 6, y: y - 3)); p.line(to: NSPoint(x: w, y: y)); p.line(to: NSPoint(x: w - 6, y: y + 3))
                p.close(); p.fill()
            }
        }

        let glyphRange = lm.glyphRange(forBoundingRect: visible, in: tc)
        lm.enumerateLineFragments(forGlyphRange: glyphRange) { rect, _, _, gr, _ in
            let ci = lm.characterIndexForGlyph(at: gr.location)
            let line = table.line(of: ci)
            if table.lineStart(line) != ci { return }
            drawLine(line, fragment: rect)
        }
        let extra = lm.extraLineFragmentRect
        if extra.height > 0, extra.maxY >= visible.minY, extra.minY <= visible.maxY {
            drawLine(table.lineCount - 1, fragment: extra)
        }
    }

    private var hovering = false
    private var hoverArea: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let a = hoverArea { removeTrackingArea(a) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(a); hoverArea = a
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; hoveredGroup = nil; needsDisplay = true }
    override func mouseMoved(with event: NSEvent) {
        var group: String?
        if annotationWidth > 0, region(atX: convert(event.locationInWindow, from: nil).x) == .annotation, let line = line(for: event) {
            group = annotations?[line]?.group
        }
        if group != hoveredGroup { hoveredGroup = group; needsDisplay = true }
    }

    /// The area under `x`: the annotation column first, then today's comment "+", fold marker and breakpoint areas.
    func region(atX x: CGFloat) -> GutterRegion {
        if x < annotationWidth { return .annotation }
        if editor.onCommentRequested != nil, x - annotationWidth <= 18 { return .comment }
        if x >= ruleThickness - 24 { return .fold }
        return .breakpoint
    }

    private func line(for event: NSEvent) -> Int? {
        guard let tv = scrollView?.documentView as? NSTextView else { return nil }
        let p = tv.convert(event.locationInWindow, from: nil)
        return editor.lineTable.line(of: tv.characterIndexForInsertion(at: NSPoint(x: 0, y: p.y)))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let provider = editor.gutterMenuProvider, let line = line(for: event) else { return super.menu(for: event) }
        return provider(line, region(atX: convert(event.locationInWindow, from: nil).x) == .annotation)
    }

    private func drawFoldMarker(_ line: Int, y: CGFloat, h: CGFloat, w: CGFloat, theme: EditorTheme) {
        let folded = editor.fold(atLine: line) != nil
        guard folded || editor.foldRegion(startingAtLine: line) != nil else { return }
        theme.gutterText.withAlphaComponent(hovering || folded ? 1 : 0.45).setFill()
        let cx = w - 15, cy = y + h / 2
        let p = NSBezierPath()
        if folded {
            p.move(to: NSPoint(x: cx - 2, y: cy - 4)); p.line(to: NSPoint(x: cx + 3, y: cy)); p.line(to: NSPoint(x: cx - 2, y: cy + 4))
        } else {
            p.move(to: NSPoint(x: cx - 4, y: cy - 2)); p.line(to: NSPoint(x: cx + 4, y: cy - 2)); p.line(to: NSPoint(x: cx, y: cy + 3))
        }
        p.close(); p.fill()
    }

    /// Click in the gutter toggles a breakpoint on that line; the fold marker area toggles folding; the annotation
    /// column reports the line to the host.
    override func mouseDown(with event: NSEvent) {
        guard let line = line(for: event) else { return }
        switch region(atX: convert(event.locationInWindow, from: nil).x) {
        case .annotation: editor.onGutterAnnotationClicked?(line)
        case .comment: editor.onCommentRequested?(line)
        case .fold: editor.toggleFold(line: line)
        case .breakpoint: editor.toggleBreakpoint(line: line)
        }
    }

    private func color(for s: DiagnosticSeverity, _ t: EditorTheme) -> NSColor {
        switch s {
        case .error: return t.errorColor
        case .warning: return t.warningColor
        default: return t.infoColor
        }
    }

    @objc func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        guard let tv = scrollView?.documentView as? NSTextView else { return "" }
        let p = tv.convert(point, from: self)
        let idx = tv.characterIndexForInsertion(at: NSPoint(x: 0, y: p.y))
        let line = editor.lineTable.line(of: idx)
        if point.x < annotationWidth { return annotations?[line]?.tooltip ?? "" }
        return messagesByLine[line]?.joined(separator: "\n") ?? ""
    }

    func setDiagnostics(_ items: [(line: Int, severity: DiagnosticSeverity, message: String)]) {
        severityByLine.removeAll(); messagesByLine.removeAll()
        for d in items {
            if let cur = severityByLine[d.line] { if d.severity.rawValue < cur.rawValue { severityByLine[d.line] = d.severity } }
            else { severityByLine[d.line] = d.severity }
            messagesByLine[d.line, default: []].append(d.message)
        }
        needsDisplay = true
    }
}
