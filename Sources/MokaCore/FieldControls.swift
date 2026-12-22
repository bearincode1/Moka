import AppKit

/// The look shared by the form fields of the sheets: a 38-pt rounded box (continuous corners, radius 10) with the
/// theme's quiet fill and a hairline rim, which turns the accent colour while the field has the keyboard focus.
public enum FieldStyle {
    public static let height: CGFloat = 38
    /// In a tool window, next to its search boxes.
    public static let compactHeight: CGFloat = ChromeSearchField.height
    public static let radius: CGFloat = 10
    public static let paddingH: CGFloat = 12

    @MainActor public static func drawBox(in rect: NSRect, theme t: ChromeTheme, focused: Bool, hovering: Bool, enabled: Bool) {
        let box = rect.insetBy(dx: 0.5, dy: 0.5)
        let radius = rect.height <= compactHeight ? ChromeSearchField.radius : radius
        let path = CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let base = t.inputFill
        ctx.addPath(path)
        ctx.setFillColor((hovering && enabled ? (base.blended(withFraction: 0.04, of: t.text) ?? base) : base).cgColor)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor((focused ? t.accent : t.inputRim).cgColor)
        ctx.setLineWidth(focused ? 1.5 : 1)
        ctx.strokePath()
    }
}

/// A pop-up field: the selected item's image and title in a `FieldStyle` box, with a chevron on the right. The menu,
/// keyboard handling and accessibility are the system pop-up button's; only the drawing changes.
open class FieldPopUpButton: NSPopUpButton {
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?
    private var observer: NSObjectProtocol?
    /// Shown, dimmed, when no item is selected.
    public var placeholder = ""
    /// Called with the new index when the user picks an item. Unused when a caller sets its own target and action.
    public var onChange: ((Int) -> Void)?

    public override init(frame: NSRect, pullsDown: Bool) {
        super.init(frame: frame, pullsDown: false)
        isBordered = false
        font = UI.Font.ui(14)
        translatesAutoresizingMaskIntoConstraints = false
        focusRingType = .none
        height = heightAnchor.constraint(equalToConstant: FieldStyle.height)
        height.isActive = true
        target = self
        action = #selector(choiceChanged)
        observer = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }
    }
    public convenience init() { self.init(frame: .zero, pullsDown: false) }
    public convenience init(compact: Bool) { self.init(); if compact { height.constant = FieldStyle.compactHeight } }
    private var height: NSLayoutConstraint!
    @available(*, unavailable) public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    @objc private func choiceChanged() { onChange?(indexOfSelectedItem) }

    open override var acceptsFirstResponder: Bool { isEnabled }
    open override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    open override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }
    private var isFocused: Bool { window?.firstResponder === self && window?.isKeyWindow == true }

    open override var intrinsicContentSize: NSSize { NSSize(width: 160, height: height?.constant ?? FieldStyle.height) }
    /// The box fills the bounds: no system bezel margin, so it lines up with the other fields.
    open override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }

    open override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(tracking!)
    }
    open override func mouseEntered(with event: NSEvent) { hovering = true }
    open override func mouseExited(with event: NSEvent) { hovering = false }
    open override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    /// Where the title and image go (for tests and drawing).
    var contentRect: NSRect { bounds.insetBy(dx: FieldStyle.paddingH, dy: 0) }

    open override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        FieldStyle.drawBox(in: bounds, theme: t, focused: isFocused, hovering: hovering, enabled: isEnabled)
        var x = FieldStyle.paddingH
        let item = selectedItem
        if let image = item?.image {
            let side = min(image.size.height, bounds.height - 12)
            let w = side * image.size.width / max(1, image.size.height)
            image.draw(in: NSRect(x: x, y: (bounds.height - side) / 2, width: w, height: side), from: .zero, operation: .sourceOver,
                       fraction: isEnabled ? 1 : 0.5, respectFlipped: true, hints: nil)
            x += w + 9
        }
        let p = NSMutableParagraphStyle(); p.lineBreakMode = .byTruncatingTail
        let title = item?.title ?? ""
        let shown = title.isEmpty ? placeholder : title
        let colour = (title.isEmpty || !isEnabled) ? t.secondaryText : t.text
        let f = font ?? UI.Font.ui(14)
        let h = ceil(f.ascender - f.descender)
        let chevronSpace: CGFloat = 28
        (shown as NSString).draw(in: NSRect(x: x, y: (bounds.height - h) / 2, width: max(0, bounds.width - x - chevronSpace), height: h),
                                 withAttributes: [.font: f, .foregroundColor: colour, .paragraphStyle: p])
        FolioIcons.drawArrow(right: bounds.width - FieldStyle.paddingH + 1, midY: bounds.midY, size: 14, colour: t.secondaryText)
    }
}

/// Fields of one line. AppKit's own single-line mode places the text as if its font had 13 pt, so at any other interface
/// size it sits too low or too high, and jumps when editing starts.
@MainActor public final class OneLine: NSObject {
    private static let shared = OneLine()

    public static func set(_ field: NSTextField) {
        field.cell?.usesSingleLineMode = false
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        NotificationCenter.default.removeObserver(shared, name: NSControl.textDidChangeNotification, object: field)
        NotificationCenter.default.addObserver(shared, selector: #selector(changed(_:)), name: NSControl.textDidChangeNotification, object: field)
    }

    @objc private func changed(_ note: Notification) { Self.flatten((note.object as? NSControl)?.currentEditor()) }

    /// The caret in the text's colour, as in the editor, instead of the system's accent.
    static func inkCaret(of field: NSTextField) {
        (field.currentEditor() as? NSTextView)?.insertionPointColor = ChromeTheme.current(for: field).text
    }

    /// Turns pasted line breaks into spaces.
    static func flatten(_ editor: NSText?) {
        guard let editor = editor as? NSTextView, !editor.hasMarkedText(), editor.string.contains(where: \.isNewline) else { return }
        let after = (editor.string as NSString).length - editor.selectedRange().location
        let text = editor.string.split(whereSeparator: \.isNewline).joined(separator: " ")
        editor.string = text
        editor.setSelectedRange(NSRange(location: max(0, (text as NSString).length - after), length: 0))
    }
}

/// A plain text field whose caret takes the text's colour.
open class InkField: NSTextField {
    open override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        OneLine.inkCaret(of: self)
        return ok
    }
}

/// A single-line text field in a `FieldStyle` box: the editable field sits inside with the box's padding.
public final class FieldTextBox: NSView {
    public let field: NSTextField
    private var observers: [NSObjectProtocol] = []
    private var trailing: NSLayoutConstraint!
    /// Room on the right of the text (for a button drawn over the box).
    public var trailingPadding: CGFloat = FieldStyle.paddingH { didSet { trailing.constant = -trailingPadding } }

    private let leadingIcon: NSImageView?
    /// The microphone at the box's trailing edge, once `enableDictation` has added it.
    public private(set) var dictationButton: DictationButton?
    private let isSecure: Bool

    /// `leadingSymbol` draws a symbol before the text (a magnifier for a search box); `secure` hides what is typed.
    public init(placeholder: String, height: CGFloat = FieldStyle.height, leadingSymbol: String? = nil, secure: Bool = false) {
        field = secure ? NSSecureTextField() : InkField()
        leadingIcon = leadingSymbol.flatMap { FolioIconButton.glyph($0, size: 14) }.map { NSImageView(image: $0) }
        isSecure = secure
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        field.placeholderString = placeholder
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = UI.Font.ui(14)
        OneLine.set(field)
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: height),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        if let icon = leadingIcon {
            icon.symbolConfiguration = .init(pointSize: 12, weight: .medium)
            icon.translatesAutoresizingMaskIntoConstraints = false
            addSubview(icon)
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: FieldStyle.paddingH - 1),
                icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
            ])
        } else {
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: FieldStyle.paddingH).isActive = true
        }
        trailing = field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -FieldStyle.paddingH)
        trailing.isActive = true
        let nc = NotificationCenter.default
        for name in [NSControl.textDidBeginEditingNotification, NSControl.textDidEndEditingNotification] {
            observers.append(nc.addObserver(forName: name, object: field, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.needsDisplay = true }
            })
        }
        observers.append(nc.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshColours() }
        })
        refreshColours()
    }
    @available(*, unavailable) public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    /// Adds a microphone that dictates into the field. Does nothing where dictation cannot be offered, or in a
    /// box that hides what is typed.
    public func enableDictation(controller: DictationController? = nil) {
        let controller = controller ?? .shared
        guard dictationButton == nil, !isSecure, controller.isAvailable else { return }
        let button = DictationButton(controller: controller)
        button.singleLine = true
        button.editor = { [weak self] in
            guard let self, let window = self.window else { return nil }
            if let editing = self.field.currentEditor() as? NSTextView { return editing }
            guard window.makeFirstResponder(self.field), let editing = self.field.currentEditor() as? NSTextView else { return nil }
            // Focusing a field selects all of it; dictation adds to what is there.
            editing.setSelectedRange(NSRange(location: (editing.string as NSString).length, length: 0))
            return editing
        }
        addSubview(button)
        NSLayoutConstraint.activate([
            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        trailingPadding = 6 + DictationButton.side + 4
        dictationButton = button
        // The field editor moves on to the next field: a run must not follow it there.
        observers.append(NotificationCenter.default.addObserver(forName: NSControl.textDidEndEditingNotification, object: field,
                                                                queue: nil) { [weak button] _ in
            MainActor.assumeIsolated { button?.stopIfActive() }
        })
    }

    /// True while the field is being edited (its field editor is the window's first responder).
    public var isFocused: Bool { field.currentEditor() != nil && window?.isKeyWindow == true }

    private func refreshColours() {
        let t = ChromeTheme.current(for: self)
        field.textColor = t.text
        leadingIcon?.contentTintColor = t.secondaryText
        // Setting the coloured one clears the plain one.
        if let p = field.placeholderString ?? field.placeholderAttributedString?.string {
            field.placeholderAttributedString = NSAttributedString(string: p, attributes: [.font: field.font ?? UI.Font.ui(14), .foregroundColor: t.secondaryText])
        }
        needsDisplay = true
    }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refreshColours() }
    public override func draw(_ dirtyRect: NSRect) {
        FieldStyle.drawBox(in: bounds, theme: ChromeTheme.current(for: self), focused: isFocused, hovering: false, enabled: true)
    }
    public override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(field) }
}
