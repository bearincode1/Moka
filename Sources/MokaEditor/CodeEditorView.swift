import AppKit
import MokaCore
import MokaSyntax

public protocol CodeEditorDelegate: AnyObject {
    func editorTextDidChange(_ editor: CodeEditorView)
    func editorSelectionDidChange(_ editor: CodeEditorView)
    /// Ask for completions at utf16 offset. Call completion on main thread. Explicit = user pressed ctrl-space.
    func editor(_ editor: CodeEditorView, completionsAt offset: Int, explicit: Bool, completion: @escaping ([CompletionItem]) -> Void)
    /// The rest of a suggestion just chosen (the import of a class), when it came without it (`resolveID`).
    func editor(_ editor: CodeEditorView, resolve item: CompletionItem, completion: @escaping (CompletionItem) -> Void)
    /// The parameters of the call at offset, or nil outside one. Call completion on main thread.
    func editor(_ editor: CodeEditorView, signatureHelpAt offset: Int, completion: @escaping (SignatureHelp?) -> Void)
    /// cmd-click or cmd-B at offset.
    func editor(_ editor: CodeEditorView, goToDefinitionAt offset: Int)
    /// The caret is about to leave for another part of the file (a search, `gg`), from where one may want to come back.
    func editorWillJump(_ editor: CodeEditorView)
    /// `vimStatus` is another.
    func editorVimStatusChanged(_ editor: CodeEditorView)
    /// Hover (mouse rests ~600ms over text). Return markdown/plain text or nil.
    func editor(_ editor: CodeEditorView, hoverAt offset: Int, completion: @escaping (String?) -> Void)
}

public extension CodeEditorDelegate {
    func editorWillJump(_ editor: CodeEditorView) {}
    func editorVimStatusChanged(_ editor: CodeEditorView) {}
    func editorSelectionDidChange(_ editor: CodeEditorView) {}
    func editor(_ editor: CodeEditorView, completionsAt offset: Int, explicit: Bool, completion: @escaping ([CompletionItem]) -> Void) { completion([]) }
    func editor(_ editor: CodeEditorView, resolve item: CompletionItem, completion: @escaping (CompletionItem) -> Void) { completion(item) }
    func editor(_ editor: CodeEditorView, signatureHelpAt offset: Int, completion: @escaping (SignatureHelp?) -> Void) { completion(nil) }
    func editor(_ editor: CodeEditorView, goToDefinitionAt offset: Int) {}
    func editor(_ editor: CodeEditorView, hoverAt offset: Int, completion: @escaping (String?) -> Void) { completion(nil) }
}

struct DiagItem {
    var range: NSRange
    var diag: Diagnostic
}

/// A view shown under one line of the document, pushing the text below it down.
public struct EditorAnnotation {
    /// Zero-based line index.
    public let line: Int
    public let view: NSView
    public init(line: Int, view: NSView) { self.line = line; self.view = view }
}

public final class CodeEditorView: NSView, NSTextStorageDelegate, NSTextViewDelegate {
    public weak var delegate: CodeEditorDelegate?

    let scrollView = NSScrollView()
    let editorTextView: EditorTextView
    var gutter: GutterView!
    var highlighter: SyntaxHighlighter
    let lineTable = LineTable()
    var theme: EditorTheme
    private struct ThemeApplyKey: Equatable { var generation: Int; var dark: Bool }
    private var appliedThemeKey: ThemeApplyKey?
    /// Number of times a theme was applied (diagnostics and tests).
    private(set) var themeApplyCount = 0
    var settings: AppSettings
    var font: NSFont = UI.Font.monoUI(13)
    var loading = false
    var suppressDelegate = false
    var revision = 0
    var diagItems: [DiagItem] = []
    /// The text that has its colours, except for what was edited since and is coloured next turn.
    var freshRange = NSRange(location: 0, length: 0)
    private var staleRange = NSRange(location: 0, length: 0)
    var lastDigits = 3
    var folds: [Fold] = []
    var regionCache: [FoldRegion]?
    var regionByLine: [Int: FoldRegion] = [:]
    var regionMapDirty = true
    var regionTimer: DispatchWorkItem?
    var extraSelections: [NSRange] = []
    var internalSelection = false
    var applyingMulti = false
    var optionMouse = false
    /// Vim's keys, when the user wants them.
    private(set) var vim: VimController?
    var vimLine: VimLine?
    /// Moka selects to show a place: nothing the user chose.
    private var isRevealing = false
    lazy var completion = CompletionController(editor: self)
    lazy var hover = HoverController(editor: self)
    lazy var signature = SignatureController(editor: self)
    private var _language: Language
    /// Strong reference so a clone keeps the shared storage alive (layout managers hold it unowned).
    private var sharedStorage: NSTextStorage?
    private var isCloneView = false
    private var detached = false
    private var clones: [WeakEditor] = []
    private final class WeakEditor { weak var editor: CodeEditorView?; init(_ e: CodeEditorView) { editor = e } }

    /// True for a secondary view created with `init(cloneOf:)`.
    public var isClone: Bool { isCloneView && !detached }
    /// The view that owns the text storage (nil for a primary editor, or once detached).
    public private(set) weak var primaryEditor: CodeEditorView?

    public var textView: NSTextView { editorTextView }
    /// Adds the host's items (Ask Agent…, Fix with Agent…) to the editor's context menu.
    public var contextMenuExtender: ((NSMenu) -> Void)?

    /// The selection's bounding rect in this view's coordinates (the caret's line when nothing is selected).
    public func selectionRect() -> NSRect? {
        guard let lm = editorTextView.layoutManager, let tc = editorTextView.textContainer else { return nil }
        let r = editorTextView.selectedRange()
        let glyphs = lm.glyphRange(forCharacterRange: NSRange(location: r.location, length: max(r.length, 0)), actualCharacterRange: nil)
        var rect: NSRect
        if r.length > 0 {
            rect = lm.boundingRect(forGlyphRange: glyphs, in: tc)
        } else if glyphs.location >= lm.numberOfGlyphs, !lm.extraLineFragmentRect.isEmpty {
            // The caret in an empty document or after a final newline: the extra line, which has no glyph to ask about.
            rect = lm.extraLineFragmentRect
        } else if lm.numberOfGlyphs > 0 {
            rect = lm.lineFragmentRect(forGlyphAt: min(glyphs.location, lm.numberOfGlyphs - 1), effectiveRange: nil)
        } else {
            return nil
        }
        rect.origin.x += editorTextView.textContainerOrigin.x
        rect.origin.y += editorTextView.textContainerOrigin.y
        let visible = convert(rect, from: editorTextView).intersection(bounds)
        return visible.isEmpty ? nil : visible
    }

    public var language: Language {
        get { _language }
        set {
            if let p = primaryEditor, !detached { p.language = newValue; return }
            guard newValue != _language else { return }
            applyLanguage(newValue)
            for c in liveClones() { c.applyLanguage(newValue) }
        }
    }

    private func applyLanguage(_ newValue: Language) {
        _language = newValue
        regionCache = nil
        highlighter = SyntaxHighlighter(language: newValue)
        highlighter.reset(text: storage.mutableString)
        clearHighlightAttributes()
        freshRange = NSRange(location: 0, length: 0)
        refreshVisibleHighlight()
    }

    private func liveClones() -> [CodeEditorView] {
        clones.removeAll { $0.editor == nil }
        return clones.compactMap { $0.editor }
    }

    var storage: NSTextStorage { editorTextView.textStorage! }

    public convenience init(language: Language, settings: AppSettings) {
        self.init(language: language, settings: settings, sharing: nil, primary: nil)
    }

    /// Creates a second view on the same text: shares the NSTextStorage (edits, undo, and dirty state in the app flow through the primary).
    public convenience init(cloneOf primary: CodeEditorView) {
        // Always clone the root primary, never a clone of a clone.
        let root = primary.primaryEditor ?? primary
        self.init(language: root.language, settings: root.settings, sharing: root.storage, primary: root)
        root.clones.append(WeakEditor(self))
    }

    private init(language: Language, settings: AppSettings, sharing shared: NSTextStorage?, primary: CodeEditorView?) {
        _language = language
        self.settings = settings
        highlighter = SyntaxHighlighter(language: language)
        theme = primary?.theme ?? EditorTheme.current(for: NSApp?.effectiveAppearance ?? NSAppearance.currentDrawing())
        isCloneView = primary != nil
        sharedStorage = shared

        let storage = shared ?? NSTextStorage()
        let lm = NSLayoutManager()
        lm.allowsNonContiguousLayout = true
        lm.backgroundLayoutEnabled = true
        storage.addLayoutManager(lm)
        let container = NSTextContainer(size: NSSize(width: 1e7, height: 1e7))
        container.widthTracksTextView = false
        container.lineFragmentPadding = 4
        lm.addTextContainer(container)
        editorTextView = EditorTextView(frame: .zero, textContainer: container)

        super.init(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        editorTextView.owner = self
        self.primaryEditor = primary
        if primary == nil {
            storage.delegate = self
        }
        lm.delegate = self
        configureTextView()

        scrollView.documentView = editorTextView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        // The text view paints its own background; a scroll-view background layer can end up above the
        // document on recent macOS and hide the text.
        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.contentView.postsBoundsChangedNotifications = true
        addSubview(scrollView)
        gutter = GutterView(scrollView: scrollView, editor: self)
        addSubview(gutter)
        NSLayoutConstraint.activate([
            gutter.leadingAnchor.constraint(equalTo: leadingAnchor),
            gutter.topAnchor.constraint(equalTo: topAnchor),
            gutter.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: gutter.trailingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        NotificationCenter.default.addObserver(self, selector: #selector(clipBoundsChanged),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(themesDidChange),
                                               name: ThemeRegistry.didChange, object: nil)
        // Before the theme: a second view already has its text here, and applying the theme colours it.
        lineTable.reset(storage.mutableString)
        highlighter.reset(text: storage.mutableString)
        apply(settings: settings)
        applyTheme(EditorTheme.current(for: effectiveAppearance))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        NotificationCenter.default.removeObserver(self)
        detach()
    }

    /// Detaches a clone's layout manager from the shared storage and stops receiving edits. Safe to call more than once; no-op on a primary.
    public func detach() {
        guard isCloneView, !detached else { return }
        detached = true
        NotificationCenter.default.removeObserver(self)
        if let lm = editorTextView.layoutManager {
            lm.delegate = nil
            lm.textStorage?.removeLayoutManager(lm)
        }
        primaryEditor?.clones.removeAll { $0.editor == nil || $0.editor === self }
        sharedStorage = nil
    }

    private func configureTextView() {
        let tv = editorTextView
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.isAutomaticTextCompletionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.smartInsertDeleteEnabled = false
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.isHorizontallyResizable = true
        tv.isVerticallyResizable = true
        tv.maxSize = NSSize(width: 1e7, height: 1e7)
        tv.autoresizingMask = []
        tv.textContainerInset = NSSize(width: 2, height: 4)
        tv.delegate = self
        tv.drawsBackground = true
    }

    private var lastLaidOutSize: NSSize = .zero

    public override func layout() {
        super.layout()
        if !annotations.isEmpty { layoutAnnotations() }
        let s = scrollView.contentSize
        editorTextView.minSize = NSSize(width: s.width, height: s.height)
        let f = editorTextView.frame.size
        if f.width < s.width || f.height < s.height {
            editorTextView.setFrameSize(NSSize(width: max(f.width, s.width), height: max(f.height, s.height)))
        }
        editorTextView.sizeToFit()
        // Layer-backed views don't repaint on resize by themselves: the text view starts at zero size,
        // so without this its layer keeps empty contents and the text never appears on screen.
        if editorTextView.frame.size != lastLaidOutSize {
            lastLaidOutSize = editorTextView.frame.size
            editorTextView.needsDisplay = true
            gutter?.needsDisplay = true
        }
        if let place = pendingCenter { centerOn(place) }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme(EditorTheme.current(for: effectiveAppearance))
    }

    /// Another tab takes its place or its file closes: a text view that leaves its window is not told that it lost the focus.
    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        guard window != nil, newWindow !== window else { return }
        completion.dismiss(); signature.dismiss(); hover.hide()
    }

    private let ownUndo = UndoManager()

    var isFocused: Bool { window?.firstResponder === editorTextView }

    // MARK: Public API

    public var text: String {
        get { editorTextView.string }
        set {
            if let p = primaryEditor, !detached { p.text = newValue; return }
            loading = true
            suppressDelegate = true
            defer { suppressDelegate = false }
            let attrs = baseAttributes()
            storage.setAttributedString(NSAttributedString(string: newValue, attributes: attrs))
            loading = false
            editorTextView.typingAttributes = attrs
            let ns = storage.mutableString
            lineTable.reset(ns)
            highlighter.reset(text: ns)
            clearHighlightAttributes()
            folds = []; regionCache = nil; extraSelections = []
            diagItems.removeAll(); gutter.setDiagnostics([]); gutter.changes = []
            editorTextView.undoManager?.removeAllActions()
            editorTextView.setSelectedRange(NSRange(location: 0, length: 0))
            completion.dismiss(); signature.dismiss()
            revision += 1
            freshRange = NSRange(location: 0, length: 0)
            updateGutterWidth(force: true)
            refreshVisibleHighlight()
            DispatchQueue.main.async { [weak self] in self?.refreshVisibleHighlight() }
            editorTextView.needsDisplay = true
            for c in liveClones() { c.reloadAfterSharedTextReplaced() }
        }
    }

    /// The primary replaced the whole text: rebuild this view's per-view state.
    private func reloadAfterSharedTextReplaced() {
        let ns = storage.mutableString
        lineTable.reset(ns)
        highlighter.reset(text: ns)
        clearHighlightAttributes()
        folds = []; regionCache = nil; extraSelections = []
        diagItems.removeAll(); gutter.setDiagnostics([]); gutter.changes = []
        editorTextView.setSelectedRange(NSRange(location: 0, length: 0))
        completion.dismiss(); signature.dismiss()
        revision += 1
        freshRange = NSRange(location: 0, length: 0)
        updateGutterWidth(force: true)
        refreshVisibleHighlight()
        DispatchQueue.main.async { [weak self] in self?.refreshVisibleHighlight() }
        editorTextView.needsDisplay = true
    }

    public var selectedRange: NSRange {
        get { editorTextView.selectedRange() }
        set { editorTextView.setSelectedRange(NSIntersectionRange(newValue, NSRange(location: 0, length: storage.length)).length == newValue.length ? newValue : NSRange(location: min(newValue.location, storage.length), length: 0)) }
    }

    public var cursorPosition: TextPosition {
        let loc = editorTextView.selectedRange().location
        let line = lineTable.line(of: loc)
        return TextPosition(line: line, character: loc - lineTable.lineStart(line))
    }

    private struct TextLook: Equatable { var font: NSFont, tabWidth: Int }
    private var appliedLook: TextLook?

    public func apply(settings: AppSettings) {
        self.settings = settings
        if settings.vimKeys != (vim != nil) {
            vim = settings.vimKeys ? VimController(self) : nil
            if vim == nil { vimLine?.isHidden = true; editorTextView.insertionPointColor = theme.foreground; editorTextView.needsDisplay = true }
            delegate?.editorVimStatusChanged(self)
        }
        var f: NSFont? = NSFont(name: settings.fontName, size: CGFloat(settings.fontSize))
        if f == nil { f = NSFont(name: "SFMono-Regular", size: CGFloat(settings.fontSize)) }
        let newFont = f ?? UI.Font.monoUI(CGFloat(settings.fontSize))
        // Restyling lays the whole text out again: only for a setting that changes how it looks.
        let look = TextLook(font: newFont, tabWidth: settings.tabWidth)
        guard look != appliedLook else { return }
        appliedLook = look
        font = newFont
        let attrs = baseAttributes()
        editorTextView.font = font
        editorTextView.defaultParagraphStyle = attrs[.paragraphStyle] as? NSParagraphStyle
        editorTextView.typingAttributes = attrs
        let full = NSRange(location: 0, length: storage.length)
        if full.length > 0 && !isClone {
            loading = true
            storage.beginEditing()
            storage.addAttributes([.font: font, .paragraphStyle: attrs[.paragraphStyle]!], range: full)
            storage.endEditing()
            loading = false
        }
        gutter?.updateFont(font)
        editorTextView.needsDisplay = true
    }

    func baseAttributes() -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        let charW = ("m" as NSString).size(withAttributes: [.font: font]).width
        style.defaultTabInterval = charW * CGFloat(max(1, settings.tabWidth))
        style.tabStops = []
        return [.font: font, .foregroundColor: theme.foreground, .paragraphStyle: style]
    }

    public func setDiagnostics(_ diagnostics: [Diagnostic]) {
        diagItems = diagnostics.map { d in
            let s = lineTable.offset(line: d.range.start.line, character: d.range.start.character)
            var e = lineTable.offset(line: d.range.end.line, character: d.range.end.character)
            if e <= s { e = min(storage.length, s + 1) }
            return DiagItem(range: NSRange(location: s, length: e - s), diag: d)
        }
        syncGutterDiagnostics()
        editorTextView.needsDisplay = true
    }

    func syncGutterDiagnostics() {
        gutter.setDiagnostics(diagItems.map { (lineTable.line(of: $0.range.location), $0.diag.severity, $0.diag.message) })
    }

    public func setLineChanges(_ changes: [LineChange]) {
        gutter.changes = changes
        gutter.needsDisplay = true
    }

    /// Zero-based line range covered by the current selection.
    public var selectedLines: ClosedRange<Int> {
        let range = editorTextView.selectedRange()
        let start = lineTable.line(of: range.location)
        let end = lineTable.line(of: max(range.location, range.location + max(0, range.length - 1)))
        return start...max(start, end)
    }

    /// Set by surfaces that let the user comment on lines (code review). The gutter then shows a "+" on the caret
    /// line, and clicking it reports that zero-based line.
    public var onCommentRequested: ((Int) -> Void)? {
        didSet { gutter?.needsDisplay = true }
    }

    private var annotations: [EditorAnnotation] = []
    /// The annotation views in document order, for tests and for callers that need to inspect them.
    public var annotationViews: [NSView] { annotations.map(\.view) }

    /// Shows `items` under their lines and reserves that space in the text layout, so the code below moves down.
    /// Pass an empty array to clear them. The views must have a width constraint; their height comes from
    /// `fittingSize`.
    public func setAnnotations(_ items: [EditorAnnotation]) {
        annotations.forEach { $0.view.removeFromSuperview() }
        annotations = items
        annotations.forEach { editorTextView.addSubview($0.view) }
        layoutAnnotations()
    }

    /// Places every annotation under its line, applying the reserved space one at a time because each one moves the
    /// lines below it.
    func layoutAnnotations() {
        guard let lm = editorTextView.layoutManager, let tc = editorTextView.textContainer else { return }
        tc.exclusionPaths = []
        guard !annotations.isEmpty, storage.length > 0 else { return }
        let inset = editorTextView.textContainerOrigin
        var paths: [NSBezierPath] = []
        // Several annotations can hang off one line; each one starts below the previous.
        var nextFree: [Int: CGFloat] = [:]
        for item in annotations.sorted(by: { $0.line < $1.line }) {
            let line = min(max(0, item.line), max(0, lineTable.lineCount - 1))
            let start = min(lineTable.lineStart(line), max(0, storage.length - 1))
            lm.ensureLayout(forCharacterRange: NSRange(location: start, length: 1))
            let fragment = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: start), effectiveRange: nil)
            let height = max(1, item.view.fittingSize.height)
            let top = max(fragment.maxY + 4, nextFree[line] ?? 0)
            nextFree[line] = top + height + 8
            paths.append(NSBezierPath(rect: NSRect(x: 0, y: top, width: tc.size.width, height: height + 8)))
            tc.exclusionPaths = paths
            item.view.frame = NSRect(x: inset.x + 8, y: top + 4 + inset.y, width: item.view.fittingSize.width,
                                    height: height)
        }
        editorTextView.needsLayout = true
        editorTextView.layoutSubtreeIfNeeded()
        editorTextView.sizeToFit()
        gutter?.needsDisplay = true
    }

    public func reveal(_ range: MokaCore.TextRange, select: Bool) {
        let s = lineTable.offset(line: range.start.line, character: range.start.character)
        let e = lineTable.offset(line: range.end.line, character: range.end.character)
        let r = NSRange(location: s, length: max(0, e - s))
        isRevealing = true
        defer { isRevealing = false }
        if select { editorTextView.setSelectedRange(r) }
        centerOn(s)
        if select { editorTextView.scrollRangeToVisible(r) }
    }

    public func revealOffset(_ offset: Int) {
        let o = min(max(0, offset), storage.length)
        editorTextView.setSelectedRange(NSRange(location: o, length: 0))
        centerOn(o)
    }

    /// A place asked for before the editor had a size (a restored tab): shown as soon as it has one.
    private var pendingCenter: Int?

    func centerOn(_ loc: Int) {
        guard scrollView.contentView.bounds.height > 1 else { pendingCenter = loc; return }
        pendingCenter = nil
        guard let lm = editorTextView.layoutManager, storage.length > 0 else { return }
        let c = min(loc, storage.length - 1)
        lm.ensureLayout(forCharacterRange: NSRange(location: c, length: 1))
        let g = lm.glyphIndexForCharacter(at: c)
        let rect = lm.lineFragmentRect(forGlyphAt: g, effectiveRange: nil)
        let clip = scrollView.contentView
        let h = clip.bounds.height
        var y = rect.midY + editorTextView.textContainerOrigin.y - h / 2
        y = min(max(0, y), max(0, editorTextView.frame.height - h))
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
        scrollView.reflectScrolledClipView(clip)
        editorTextView.scrollRangeToVisible(NSRange(location: loc, length: 0))
    }

    public func focus() { window?.makeFirstResponder(editorTextView) }

    // MARK: Gutter annotations (Git Blame)

    /// Per-line text shown in a column left of the line numbers (zero-based lines). nil hides the column.
    public var gutterAnnotations: [Int: GutterAnnotation]? {
        get { gutter.annotations }
        set { if gutter.annotations != newValue { gutter.annotations = newValue } }
    }
    /// Lines in the text, counting the empty line after a final newline.
    public var lineCount: Int { lineTable.lineCount }
    /// Left click in the annotation column, with its zero-based line.
    public var onGutterAnnotationClicked: ((Int) -> Void)?
    /// Builds the menu for a right click in the gutter: the zero-based line, and whether it was on an annotation.
    public var gutterMenuProvider: ((_ line: Int, _ onAnnotation: Bool) -> NSMenu?)?

    // MARK: Breakpoints & execution line (debugger)

    /// Called when the user toggles a breakpoint in the gutter (zero-based line).
    public var onBreakpointToggle: ((Int) -> Void)?

    public var breakpointLines: Set<Int> {
        get { gutter.breakpoints }
        set { gutter.breakpoints = newValue; gutter.needsDisplay = true }
    }

    func toggleBreakpoint(line: Int) {
        if gutter.breakpoints.contains(line) { gutter.breakpoints.remove(line) } else { gutter.breakpoints.insert(line) }
        gutter.needsDisplay = true
        onBreakpointToggle?(line)
    }

    /// Current debugger execution line (zero-based), highlighted in blue. nil clears it.
    /// A range whose lines get a bar in the gutter (the statement a SQL console would run); nil for none.
    public var markedRange: NSRange? {
        didSet { if markedRange != oldValue { gutter.needsDisplay = true } }
    }

    /// A UTF-16 range as lines and characters.
    public func textRange(of range: NSRange) -> MokaCore.TextRange {
        func position(_ offset: Int) -> TextPosition {
            let line = lineTable.line(of: min(max(0, offset), storage.length))
            return TextPosition(line: line, character: min(max(0, offset), storage.length) - lineTable.lineStart(line))
        }
        return MokaCore.TextRange(start: position(range.location), end: position(NSMaxRange(range)))
    }

    /// A colour behind whole lines (zero-based), except some of them.
    public struct LineTint: Equatable {
        public var lines: Range<Int>, color: NSColor, except: [Range<Int>]
        public init(lines: Range<Int>, color: NSColor, except: [Range<Int>] = []) { self.lines = lines; self.color = color; self.except = except }
    }
    public var lineTints: [LineTint] = [] {
        didSet { if lineTints.map(\.lines) != oldValue.map(\.lines) { editorTextView.needsDisplay = true } }
    }

    public var executionLine: Int? {
        didSet {
            editorTextView.needsDisplay = true
            gutter.needsDisplay = true
            if let l = executionLine { reveal(MokaCore.TextRange(start: TextPosition(line: l, character: 0), end: TextPosition(line: l, character: 0)), select: true) }
        }
    }

    public func showGoToLine() {
        let form = FormPanel(title: "Go to Line", message: "Enter line or line:column (1-based).",
                             fields: [.text(placeholder: "\(cursorPosition.line + 1)")], confirm: "Go", width: 360)
        let handle: (FormResult?) -> Void = { [weak self] r in
            guard let r, let self else { return }
            let parts = r[0].split(separator: ":").map { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard let first = parts.first, let l = first else { return }
            let col = parts.count > 1 ? (parts[1] ?? 1) : 1
            let line = min(max(0, l - 1), self.lineTable.lineCount - 1)
            let off = self.lineTable.offset(line: line, character: max(0, col - 1))
            self.revealOffset(off)
            self.focus()
        }
        if let w = window { form.begin(for: w, completion: handle) } else { handle(form.runModal()) }
    }

    func finder(_ a: NSTextFinder.Action) {
        let item = NSMenuItem()
        item.tag = a.rawValue
        window?.makeFirstResponder(editorTextView)
        editorTextView.performTextFinderAction(item)
    }
    public func performFind() { finder(.showFindInterface) }
    public func performFindReplace() { finder(.showReplaceInterface) }

    public func triggerCompletion() { completion.request(explicit: true) }
    /// An edit made by a command: it can be undone like typing.
    public func replaceText(in range: NSRange, with text: String) { replace(range, with: text) }
    public func showParameterInfo() { signature.request(explicit: true) }

    // MARK: Theme

    /// The editor colours currently applied.
    public var currentTheme: EditorTheme { theme }

    @objc private func themesDidChange() { reapplyTheme() }

    /// Re-reads the active theme and applies it, unless it is the one already applied (same registry generation and appearance).
    /// Editor background opacity (vibrancy); new editors start at `defaultBackgroundOpacity`.
    nonisolated(unsafe) public static var defaultBackgroundOpacity: CGFloat = 1
    public var backgroundOpacity: CGFloat = CodeEditorView.defaultBackgroundOpacity {
        didSet { if backgroundOpacity != oldValue { applyBackground() } }
    }

    private func applyBackground() {
        let bg = theme.background.withAlphaComponent(theme.background.alphaComponent * backgroundOpacity)
        editorTextView.backgroundColor = bg
        scrollView.backgroundColor = bg
    }

    public func reapplyTheme() {
        let key = ThemeApplyKey(generation: ThemeRegistry.shared.generation, dark: effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        guard key != appliedThemeKey else { return }
        applyTheme(EditorTheme.current(for: effectiveAppearance))
    }

    func applyTheme(_ t: EditorTheme) {
        appliedThemeKey = ThemeApplyKey(generation: ThemeRegistry.shared.generation, dark: effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        themeApplyCount += 1
        theme = t
        let tv = editorTextView
        applyBackground()
        tv.insertionPointColor = vim.map { $0.mode != .insert } == true ? .clear : t.foreground
        tv.selectedTextAttributes = [.backgroundColor: t.selection]
        scrollView.appearance = NSAppearance(named: t.isDark ? .darkAqua : .aqua)
        // The views of a file share its text. The first one may be behind another tab, where no change of theme reaches it.
        if isClone { primaryEditor?.colourPlainText(t.foreground, onlyIfChanged: true) } else { colourPlainText(t.foreground) }
        var ta = tv.typingAttributes
        ta[.foregroundColor] = t.foreground
        tv.typingAttributes = ta
        gutter?.needsDisplay = true
        freshRange = NSRange(location: 0, length: 0)
        clearHighlightAttributes()
        refreshVisibleHighlight()
        tv.needsDisplay = true
    }

    private func colourPlainText(_ colour: NSColor, onlyIfChanged: Bool = false) {
        guard storage.length > 0 else { return }
        if onlyIfChanged, storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == colour { return }
        loading = true
        storage.beginEditing()
        storage.addAttribute(.foregroundColor, value: colour, range: NSRange(location: 0, length: storage.length))
        storage.endEditing()
        loading = false
    }

    // MARK: Highlighting

    func clearHighlightAttributes() {
        guard let lm = editorTextView.layoutManager, storage.length > 0 else { return }
        lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: storage.length))
    }

    func applyHighlight(_ range: NSRange) {
        guard let lm = editorTextView.layoutManager else { return }
        let r = NSIntersectionRange(range, NSRange(location: 0, length: storage.length))
        guard r.length > 0 else { return }
        lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: r)
        for t in highlighter.tokens(in: r) {
            switch t.kind {
            case .plain, .punctuation, .operator: continue
            default: break
            }
            guard let c = theme.colors[t.kind] else { continue }
            lm.addTemporaryAttribute(.foregroundColor, value: c, forCharacterRange: NSIntersectionRange(t.range, r))
        }
    }

    func visibleExpandedRange() -> NSRange {
        guard let lm = editorTextView.layoutManager, let tc = editorTextView.textContainer, storage.length > 0 else {
            return NSRange(location: 0, length: 0)
        }
        let vis = scrollView.contentView.bounds
        let gr = lm.glyphRange(forBoundingRect: vis, in: tc)
        let cr = lm.characterRange(forGlyphRange: gr, actualGlyphRange: nil)
        let l0 = max(0, lineTable.line(of: cr.location) - 40)
        let l1 = min(lineTable.lineCount - 1, lineTable.line(of: NSMaxRange(cr)) + 40)
        let s = lineTable.lineStart(l0)
        let e = l1 + 1 < lineTable.lineCount ? lineTable.lineStart(l1 + 1) : storage.length
        return NSRange(location: s, length: max(0, e - s))
    }

    func refreshVisibleHighlight() {
        let v = visibleExpandedRange()
        if v.length == 0 { return }
        if freshRange.length > 0 && NSIntersectionRange(freshRange, v) == v {
            guard staleRange.length > 0 else { return }
            applyHighlight(NSIntersectionRange(staleRange, v))
            if NSUnionRange(staleRange, v) != v { freshRange = v }   // the rest of it, when it scrolls in
        } else {
            applyHighlight(v)
            freshRange = v
        }
        staleRange = NSRange(location: 0, length: 0)
    }

    /// Where `r` is after an edit of the text in `edited`, taking in what is new when they touch.
    private static func moved(_ r: NSRange, by edited: NSRange, _ delta: Int) -> NSRange {
        guard r.length > 0, edited.location < NSMaxRange(r) else { return r }
        if NSMaxRange(edited) <= r.location { return NSRange(location: r.location + delta, length: r.length) }
        let whole = NSUnionRange(r, edited)
        return NSRange(location: whole.location, length: whole.length + delta)
    }

    @objc private func clipBoundsChanged(_ n: Notification) {
        gutter?.needsDisplay = true
        refreshVisibleHighlight()
        hover.mouseMovedAway()
        signature.scrolled()
    }

    private var highlightPending = false
    private func scheduleVisibleHighlight() {
        guard !highlightPending else { return }
        highlightPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.highlightPending = false
            if !self.detached { self.refreshVisibleHighlight() }
        }
    }

    func updateGutterWidth(force: Bool = false) {
        let digits = max(3, String(lineTable.lineCount).count)
        if force || digits != lastDigits {
            lastDigits = digits
            gutter.updateThickness()
        }
    }

    // MARK: NSTextStorageDelegate

    public func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                            range editedRange: NSRange, changeInLength delta: Int) {
        handleStorageEdit(textStorage, editedMask, editedRange, delta)
        // Clones are not storage delegates: forward the edit so each colours its own layout manager.
        if !loading { for c in liveClones() { c.handleStorageEdit(textStorage, editedMask, editedRange, delta) } }
    }

    private func handleStorageEdit(_ textStorage: NSTextStorage, _ editedMask: NSTextStorageEditActions,
                                   _ editedRange: NSRange, _ delta: Int) {
        guard editedMask.contains(.editedCharacters), !loading else { return }
        let s = textStorage.mutableString
        lineTable.update(s, edited: editedRange, delta: delta)
        vim?.edited(editedRange, delta)
        let changed = highlighter.edit(text: s, editedRange: editedRange, changeInLength: delta)
        adjustDiagnostics(editedRange, delta)
        foldsDidEdit(editedRange, delta: delta)
        // Coloured next turn: the layout manager hears of the edit after this, and moves the colours of what follows then.
        // Now it would move the new ones too, and raise where the text has no glyphs yet.
        let edited = NSRange(location: editedRange.location, length: editedRange.length - delta)
        freshRange = Self.moved(freshRange, by: edited, delta)
        staleRange = staleRange.length == 0 ? changed : NSUnionRange(Self.moved(staleRange, by: edited, delta), changed)
        scheduleVisibleHighlight()
        updateGutterWidth()
    }

    func adjustDiagnostics(_ edited: NSRange, _ delta: Int) {
        guard !diagItems.isEmpty else { return }
        let oldLoc = edited.location
        let oldEnd = edited.location + edited.length - delta
        var out: [DiagItem] = []
        out.reserveCapacity(diagItems.count)
        for var d in diagItems {
            let e = NSMaxRange(d.range)
            if e <= oldLoc { out.append(d) }
            else if d.range.location >= oldEnd { d.range.location += delta; out.append(d) }
        }
        diagItems = out
        syncGutterDiagnostics()
    }

    // MARK: NSTextViewDelegate

    /// One for each file, whether it is in front or not: undo goes by where things were typed, so it has to know of every
    /// edit. The views of a file share its text, and so this too.
    public func undoManager(for view: NSTextView) -> UndoManager? { undoManager }
    /// Also for what is inside the editor without being its text: the find bar, after Replace All.
    public override var undoManager: UndoManager? { (detached ? self : primaryEditor ?? self).ownUndo }

    public func textViewDidChangeSelection(_ notification: Notification) {
        guard !loading else { return }
        if !internalSelection && !optionMouse && !applyingMulti && !extraSelections.isEmpty { clearExtraCarets() }
        foldsSelectionChanged()
        if let vim { vim.selectionChanged(chosen: isFocused && !isRevealing && undoManager?.isUndoing != true && undoManager?.isRedoing != true) }
        gutter.needsDisplay = true
        editorTextView.selectionMoved()
        completion.selectionChanged()
        signature.selectionChanged()
        if !suppressDelegate { delegate?.editorSelectionDidChange(self) }
    }

    /// Called by EditorTextView after any user/programmatic edit through the text system.
    func textDidChangeByEditing() {
        revision += 1
        if !applyingMulti && !extraSelections.isEmpty { clearExtraCarets() }
        if !suppressDelegate { delegate?.editorTextDidChange(self) }
        if let vim, vim.mode != .insert { return }   // a command, not typing
        completion.textChanged()
        signature.textChanged()
    }
}
