import AppKit

/// The one search box of the tool windows: a system search field (same typing, cancel button, action and delegate)
/// drawn as the theme's input box, so it matches the form fields in every theme instead of the system's dark pill.
@MainActor open class ChromeSearchField: NSSearchField {
    public static let height: CGFloat = 28
    public static let radius: CGFloat = 8

    open override class var cellClass: AnyClass? {
        get { ChromeSearchFieldCell.self }
        set {}
    }
    private var observer: NSObjectProtocol?

    public override init(frame: NSRect) {
        super.init(frame: frame)
        isBezeled = false
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        font = UI.Font.ui(13)
        OneLine.set(self)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: Self.height).isActive = true
        observer = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshColours() }
        }
        refreshColours()
    }
    @available(*, unavailable) public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    open override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.height) }
    open override var placeholderString: String? { didSet { refreshColours() } }

    private var isFocused: Bool { currentEditor() != nil && window?.isKeyWindow == true }
    open override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        OneLine.inkCaret(of: self)
        needsDisplay = true
        return ok
    }
    open override func textDidEndEditing(_ notification: Notification) { super.textDidEndEditing(notification); needsDisplay = true }
    open override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refreshColours() }

    private func refreshColours() {
        let t = ChromeTheme.current(for: self)
        textColor = t.text
        // Setting the coloured one clears the plain one.
        if let p = placeholderString ?? placeholderAttributedString?.string {
            placeholderAttributedString = NSAttributedString(string: p, attributes: [.font: font ?? UI.Font.ui(13), .foregroundColor: t.secondaryText])
        }
        needsDisplay = true
    }

    open override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: Self.radius, yRadius: Self.radius)
        t.inputFill.setFill()
        path.fill()
        (isFocused ? t.accent : t.inputRim).setStroke()
        path.lineWidth = isFocused ? 1.5 : 1
        path.stroke()
        super.draw(dirtyRect)
    }
}

/// Lays the magnifier, the text and the cancel button out inside the box, centred vertically.
final class ChromeSearchFieldCell: NSSearchFieldCell {
    override func searchButtonRect(forBounds rect: NSRect) -> NSRect {
        NSRect(x: rect.minX + 7, y: rect.midY - 8, width: 16, height: 16)
    }
    override func cancelButtonRect(forBounds rect: NSRect) -> NSRect {
        NSRect(x: rect.maxX - 22, y: rect.midY - 8, width: 16, height: 16)
    }
    override func searchTextRect(forBounds rect: NSRect) -> NSRect {
        guard rect.width > 60, rect.height > 0 else { return super.searchTextRect(forBounds: rect) }
        let f = font ?? UI.Font.ui(13)
        let h = ceil(f.ascender - f.descender + f.leading)
        return NSRect(x: rect.minX + 28, y: rect.minY + max(0, (rect.height - h) / 2), width: rect.width - 28 - 26, height: min(h, rect.height))
    }
    // While typing, AppKit sizes the field editor from the whole box unless the cell hands it the text rect itself.
    override func select(withFrame rect: NSRect, in controlView: NSView, editor textObj: NSText, delegate: Any?,
                         start selStart: Int, length selLength: Int) {
        super.select(withFrame: searchTextRect(forBounds: rect), in: controlView, editor: textObj, delegate: delegate,
                     start: selStart, length: selLength)
    }
    override func edit(withFrame rect: NSRect, in controlView: NSView, editor textObj: NSText, delegate: Any?,
                       event: NSEvent?) {
        super.edit(withFrame: searchTextRect(forBounds: rect), in: controlView, editor: textObj, delegate: delegate, event: event)
    }
}
