import AppKit

/// One field of a `FormPanel`.
public struct FormField {
    public enum Kind {
        /// A single-line text field.
        case text(initial: String, placeholder: String)
        /// A pop-up of fixed choices (the result is the chosen index).
        case choice(items: [String], images: [NSImage?], selected: Int)
        /// A text field with suggestions in a menu on its right; any text is allowed.
        case suggest(initial: String, placeholder: String, suggestions: [String])
        /// A multi-line text box: editable (a message, a note) or read-only (error output). `mono` for code and logs.
        case longText(initial: String, editable: Bool, mono: Bool, height: CGFloat)
    }
    public var label: String?
    public var kind: Kind
    public init(label: String? = nil, _ kind: Kind) { self.label = label; self.kind = kind }

    public static func text(_ label: String? = nil, initial: String = "", placeholder: String = "") -> FormField {
        FormField(label: label, .text(initial: initial, placeholder: placeholder))
    }
    public static func choice(_ label: String? = nil, items: [String], images: [NSImage?] = [], selected: Int = 0) -> FormField {
        FormField(label: label, .choice(items: items, images: images, selected: selected))
    }
    public static func suggest(_ label: String? = nil, initial: String = "", placeholder: String = "", suggestions: [String]) -> FormField {
        FormField(label: label, .suggest(initial: initial, placeholder: placeholder, suggestions: suggestions))
    }
    public static func longText(_ label: String? = nil, initial: String = "", editable: Bool = true, mono: Bool = false, height: CGFloat = 160) -> FormField {
        FormField(label: label, .longText(initial: initial, editable: editable, mono: mono, height: height))
    }
}

/// What the user entered, one value per field: the text, or for a choice the index (as `index(_:)`).
public struct FormResult: Equatable {
    public let values: [String]
    /// True when the panel was closed with its alternate button (e.g. "Copy"), not its confirm button.
    public var alternate = false
    public init(values: [String], alternate: Bool = false) { self.values = values; self.alternate = alternate }
    public subscript(_ i: Int) -> String { values.indices.contains(i) ? values[i] : "" }
    public func index(_ i: Int) -> Int { Int(self[i]) ?? 0 }
    /// The text of a field, trimmed.
    public func trimmed(_ i: Int) -> String { self[i].trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// A small dialog in the app's own style: a heading, an optional message, form fields with labels and the buttons.
/// Replaces `NSAlert` with an accessory view, whose system field and pop-up never matched the themes. It is shown as a
/// sheet on the key window (or centred when there is none), either modally (`runModal`) or with a completion.
@MainActor public final class FormPanel: NSObject {
    public let title: String
    public private(set) var message: String
    public let fields: [FormField]
    let panel: NSPanel
    private let root = RoastSheetRoot()
    private let heading = NSTextField(labelWithString: "")
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private var confirmTwin: RoastButtonTwin!
    private var cancelTwin: RoastButtonTwin?
    private var alternateTwin: RoastButtonTwin?
    private var observer: RoastAppearanceObserver?
    private var labels: [NSTextField] = []
    /// One reader per field, returning its value.
    private var readers: [() -> String] = []
    /// The first view to edit.
    private(set) var firstEditable: NSView?
    public private(set) var fieldViews: [NSView] = []
    private var completion: ((FormResult?) -> Void)?
    private var host: NSWindow?
    private var isModal = false
    /// Called when Confirm is pressed; return false to keep the panel open (e.g. invalid input).
    public var validate: ((FormResult) -> Bool)?
    private static var presented: [FormPanel] = []

    /// - Parameter alternate: a third button left of Cancel that closes the panel with `result.alternate` set.
    public init(title: String, message: String = "", fields: [FormField], confirm: String = "OK", cancel: String? = "Cancel",
                alternate: String? = nil, width: CGFloat = 440) {
        self.title = title
        self.message = message
        self.fields = fields
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        panel.isReleasedWhenClosed = false
        panel.title = title
        build(width: width, confirm: confirm, cancel: cancel, alternate: alternate)
    }

    private func build(width: CGFloat, confirm: String, cancel: String?, alternate: String?) {
        root.fill = { $0.panel }
        panel.contentView = root
        observer = RoastAppearanceObserver { [weak self] in self?.refreshRoast() }
        root.roastObserver = observer

        heading.stringValue = title
        heading.lineBreakMode = .byWordWrapping
        heading.maximumNumberOfLines = 3
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        messageLabel.stringValue = message
        messageLabel.font = UI.Font.ui(13)
        messageLabel.textColor = .secondaryLabelColor
        messageLabel.isHidden = message.isEmpty
        messageLabel.isSelectable = true

        var rows: [NSView] = [heading, messageLabel]
        for f in fields {
            let view = makeView(for: f)
            fieldViews.append(view)
            if let label = f.label {
                let l = NSTextField(labelWithString: label)
                l.font = UI.Font.ui(12, .medium)
                l.textColor = .secondaryLabelColor
                labels.append(l)
                let col = NSStackView(views: [l, view])
                col.orientation = .vertical; col.alignment = .leading; col.spacing = 6
                view.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
                rows.append(col)
            } else {
                rows.append(view)
            }
        }

        let confirmNative = FlatButton(title: confirm, style: .primary, target: nil, action: nil)
        confirmTwin = RoastButtonTwin(native: confirmNative, kind: .primary(shortcut: nil), title: confirm, key: "\r",
                                      target: self, action: #selector(confirmTapped))
        var buttonViews: [NSView] = [NSView()]
        if let alternate {
            let native = FlatButton(title: alternate, style: .secondary, target: nil, action: nil)
            let twin = RoastButtonTwin(native: native, kind: .text(quiet: true), title: alternate, target: self, action: #selector(alternateTapped))
            alternateTwin = twin
            buttonViews += twin.views
        }
        if let cancel {
            let native = FlatButton(title: cancel, style: .secondary, target: nil, action: nil)
            let twin = RoastButtonTwin(native: native, kind: .text(quiet: false), title: cancel, key: "\u{1b}",
                                       target: self, action: #selector(cancelTapped))
            cancelTwin = twin
            buttonViews += twin.views
        }
        buttonViews += confirmTwin.views
        let buttons = NSStackView(views: buttonViews)
        buttons.spacing = 8
        rows.append(buttons)

        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.setCustomSpacing(8, after: heading)
        if let last = rows.dropLast().last { stack.setCustomSpacing(22, after: last) }
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 22),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
            root.widthAnchor.constraint(equalToConstant: width),
        ])
        for v in rows where v !== heading { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        heading.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
        refreshRoast()
        for _ in 0..<2 {
            root.layoutSubtreeIfNeeded()
            panel.setContentSize(root.fittingSize)
        }
    }

    private func makeView(for f: FormField) -> NSView {
        switch f.kind {
        case .text(let initial, let placeholder):
            let box = FieldTextBox(placeholder: placeholder)
            box.field.stringValue = initial
            box.field.setAccessibilityLabel(f.label ?? title)
            readers.append { box.field.stringValue }
            if firstEditable == nil { firstEditable = box.field }
            return box
        case .choice(let items, let images, let selected):
            let pop = FieldPopUpButton()
            for (i, t) in items.enumerated() {
                pop.addItem(withTitle: t)
                if images.indices.contains(i) { pop.lastItem?.image = images[i] }
            }
            if items.indices.contains(selected) { pop.selectItem(at: selected) }
            pop.setAccessibilityLabel(f.label ?? title)
            readers.append { String(pop.indexOfSelectedItem) }
            if firstEditable == nil { firstEditable = pop }
            return pop
        case .suggest(let initial, let placeholder, let suggestions):
            let box = FieldSuggestBox(placeholder: placeholder, suggestions: suggestions)
            box.field.stringValue = initial
            box.field.setAccessibilityLabel(f.label ?? title)
            readers.append { box.field.stringValue }
            if firstEditable == nil { firstEditable = box.field }
            return box
        case .longText(let initial, let editable, let mono, let height):
            let box = FieldTextArea(editable: editable, mono: mono, height: height)
            box.textView.string = initial
            box.textView.setAccessibilityLabel(f.label ?? title)
            readers.append { box.textView.string }
            if editable, firstEditable == nil { firstEditable = box.textView }
            return box
        }
    }

    /// Replaces the text under the heading (e.g. when a choice in the form changes what it describes).
    public func setMessage(_ text: String) {
        message = text
        messageLabel.stringValue = text
        messageLabel.isHidden = text.isEmpty
    }

    /// The values as they stand.
    public var result: FormResult { FormResult(values: readers.map { $0() }) }

    func refreshRoast() {
        let isRoast = IconCatalog.isRoast(for: root)
        confirmTwin?.apply(isRoast: isRoast)
        cancelTwin?.apply(isRoast: isRoast)
        alternateTwin?.apply(isRoast: isRoast)
        heading.font = isRoast ? UI.Font.heading(20) : UI.Font.ui(16, .semibold)
        root.needsLayout = true
    }

    // MARK: Presenting

    /// Shows the panel modally (as a sheet on the key window when there is one) and returns the values, or nil when cancelled.
    public func runModal() -> FormResult? {
        var out: FormResult?
        isModal = true
        completion = { out = $0 }
        host = NSApp.keyWindow ?? NSApp.mainWindow
        if let host { host.beginSheet(panel) } else { panel.center(); panel.makeKeyAndOrderFront(nil) }
        panel.makeFirstResponder(firstEditable)
        NSApp.runModal(for: panel)
        return out
    }

    /// Shows the panel as a sheet on `window` (centred when nil) and calls `completion` with the values, or nil when cancelled.
    public func begin(for window: NSWindow?, completion: @escaping (FormResult?) -> Void) {
        self.completion = completion
        Self.presented.append(self)
        host = window
        if let window { window.beginSheet(panel) } else { panel.center(); panel.makeKeyAndOrderFront(nil) }
        panel.makeFirstResponder(firstEditable)
    }

    private func finish(_ r: FormResult?) {
        if isModal { NSApp.stopModal() }
        if let host { host.endSheet(panel) } else { panel.orderOut(nil) }
        let c = completion
        completion = nil
        Self.presented.removeAll { $0 === self }
        c?(r)
    }

    @objc private func confirmTapped() {
        let r = result
        if let validate, !validate(r) { NSSound.beep(); return }
        finish(r)
    }
    @objc private func cancelTapped() { finish(nil) }
    @objc private func alternateTapped() { finish(FormResult(values: result.values, alternate: true)) }

    // MARK: Test hooks

    var snapshotView: NSView { root }
    var headingFontForTesting: NSFont { heading.font ?? UI.Font.ui(12) }
    var visibleButtonsForTesting: [NSButton] { [cancelTwin?.visible, confirmTwin.visible].compactMap { $0 } }
    func confirmForTesting() { confirmTapped() }
    func cancelForTesting() { cancelTapped() }
    func setText(_ i: Int, _ s: String) {
        switch fieldViews[i] {
        case let b as FieldTextBox: b.field.stringValue = s
        case let b as FieldSuggestBox: b.field.stringValue = s
        case let b as FieldTextArea: b.textView.string = s
        case let p as FieldPopUpButton: p.selectItem(withTitle: s)
        default: break
        }
    }
}

/// A `FieldTextBox` with a chevron on the right that offers suggestions; picking one fills the field.
public final class FieldSuggestBox: NSView {
    public var field: NSTextField { box.field }
    /// The text, typed or picked.
    public var stringValue: String {
        get { field.currentEditor()?.string ?? field.stringValue }
        set { field.stringValue = newValue }
    }
    private let box: FieldTextBox
    /// The offered values; may change while the panel is up (e.g. once an agent reports its models).
    public var suggestions: [String] { didSet { chevron.isHidden = suggestions.isEmpty; box.trailingPadding = suggestions.isEmpty ? FieldStyle.paddingH : 34 } }
    private let chevron = NSButton()
    /// Called with the value the user picked from the suggestions.
    public var onPick: ((String) -> Void)?

    public init(placeholder: String, suggestions: [String]) {
        box = FieldTextBox(placeholder: placeholder)
        self.suggestions = suggestions
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(box)
        chevron.isBordered = false
        chevron.image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: "Suggestions")?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        chevron.contentTintColor = .secondaryLabelColor
        chevron.target = self; chevron.action = #selector(showSuggestions)
        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.isHidden = suggestions.isEmpty
        addSubview(chevron)
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: leadingAnchor), box.trailingAnchor.constraint(equalTo: trailingAnchor),
            box.topAnchor.constraint(equalTo: topAnchor), box.bottomAnchor.constraint(equalTo: bottomAnchor),
            chevron.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8), chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.widthAnchor.constraint(equalToConstant: 22), chevron.heightAnchor.constraint(equalToConstant: 22),
        ])
        if !suggestions.isEmpty { box.trailingPadding = 34 }
    }
    @available(*, unavailable) public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func showSuggestions() {
        let menu = NSMenu()
        for s in suggestions {
            let item = NSMenuItem(title: s, action: #selector(pick(_:)), keyEquivalent: "")
            item.target = self
            item.state = s == field.stringValue ? .on : .off
            menu.addItem(item)
        }
        menu.minimumWidth = bounds.width
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height + 4), in: self)
    }
    @objc private func pick(_ item: NSMenuItem) { field.stringValue = item.title; onPick?(item.title) }
}

/// A scrolling multi-line text box in the `FieldStyle` look.
public final class FieldTextArea: NSView {
    public let textView: NSTextView
    private let scroll = NSScrollView()
    private var observer: NSObjectProtocol?
    private var viewportObserver: NSObjectProtocol?
    /// The microphone in the box's bottom trailing corner, once `enableDictation` has added it.
    public private(set) var dictationButton: DictationButton?

    /// Adds a microphone that dictates into the text. Does nothing where dictation cannot be offered.
    public func enableDictation(controller: DictationController? = nil) {
        let controller = controller ?? .shared
        guard dictationButton == nil, textView.isEditable, controller.isAvailable else { return }
        let button = DictationButton(controller: controller)
        button.editor = { [weak self] in
            guard let self, let window = self.window else { return nil }
            if window.firstResponder !== self.textView, !window.makeFirstResponder(self.textView) { return nil }
            return self.textView
        }
        addSubview(button)
        NSLayoutConstraint.activate([
            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            button.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])
        dictationButton = button
    }

    /// - Parameter textView: a text view of the caller's own (e.g. one with a placeholder); a plain one by default.
    public init(editable: Bool, mono: Bool, height: CGFloat, textView custom: NSTextView? = nil) {
        self.textView = custom ?? NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: height))
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        textView.isEditable = editable
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.font = mono ? UI.Font.monoUI(12) : UI.Font.ui(13)
        textView.textContainerInset = NSSize(width: 3, height: 8)   // text lines up with the single-line fields
        textView.isAutomaticQuoteSubstitutionEnabled = false
        // The text view is the scroll view's document: it grows downwards only, and its lines wrap at its own width,
        // which `fitTextViewToViewport` keeps at the viewport's.
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineBreakMode = .byWordWrapping
        scroll.documentView = textView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: height),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4), scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: 4), scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
        // The viewport's width is what the text view follows, whichever way the box is resized.
        scroll.contentView.postsFrameChangedNotifications = true
        viewportObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification,
                                                                  object: scroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.fitTextViewToViewport() }
        }
        observer = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshColours() }
        }
        refreshColours()
    }
    @available(*, unavailable) public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    deinit {
        for observer in [observer, viewportObserver].compactMap({ $0 }) { NotificationCenter.default.removeObserver(observer) }
    }

    public override func layout() {
        super.layout()
        fitTextViewToViewport()
    }

    /// Keeps the text view exactly as wide as the scroll view's viewport (and at least as tall), so its lines wrap at
    /// what is shown and the box scrolls only vertically.
    private func fitTextViewToViewport() {
        let viewport = scroll.contentView.bounds.size
        guard viewport.width > 0 else { return }
        var size = textView.frame.size
        guard abs(size.width - viewport.width) > 0.5 || size.height < viewport.height else { return }
        size.width = viewport.width
        size.height = max(size.height, viewport.height)
        textView.setFrameSize(size)
    }

    private func refreshColours() {
        let t = ChromeTheme.current(for: self)
        textView.textColor = t.text
        textView.insertionPointColor = t.text
        needsDisplay = true
    }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refreshColours() }
    public override func draw(_ dirtyRect: NSRect) {
        let focused = window?.firstResponder === textView && window?.isKeyWindow == true
        FieldStyle.drawBox(in: bounds, theme: ChromeTheme.current(for: self), focused: focused && textView.isEditable, hovering: false, enabled: true)
    }
}
