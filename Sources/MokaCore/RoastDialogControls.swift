import AppKit

/// A dialog button that exists twice, the native look and the Roast `RoastButton`; `apply(isRoast:)` shows one and hides
/// the other, so a theme flip never rebuilds the sheet. Exactly one of the two owns the key equivalent at a time.
@MainActor public final class RoastButtonTwin {
    public let native: NSButton
    public let roast: RoastButton
    private let key: String
    private let mask: NSEvent.ModifierFlags

    /// - Parameters:
    ///   - native: today's button (its own key equivalent is managed here).
    ///   - kind: the Roast kind; give `.primary(shortcut:)` a label that equals the real binding, or nil for none.
    ///   - key / modifiers: the real binding (Return, Escape or none).
    public init(native: NSButton, kind: ButtonKind, title: String, key: String = "", modifiers: NSEvent.ModifierFlags = [],
                leadingImage: NSImage? = nil, target: AnyObject?, action: Selector?) {
        self.native = native
        self.key = key
        self.mask = modifiers
        roast = RoastButton(kind: kind, title: title, target: target, action: action)
        roast.leadingImage = leadingImage
        roast.translatesAutoresizingMaskIntoConstraints = false
        roast.heightAnchor.constraint(equalToConstant: 30).isActive = true
        native.target = target
        native.action = action
        apply(isRoast: false)
    }

    /// Both buttons, to put in one stack: the hidden one is detached by the stack.
    public var views: [NSView] { [native, roast] }
    public var visible: NSButton { native.isHidden ? roast : native }

    public var title: String {
        get { native.title }
        set { native.title = newValue; roast.title = newValue }
    }
    public var isEnabled: Bool {
        get { native.isEnabled }
        set { native.isEnabled = newValue; roast.isEnabled = newValue }
    }

    /// The key equivalent of the button that is showing.
    public var visibleKeyEquivalent: String { visible.keyEquivalent }

    public func apply(isRoast: Bool) {
        native.isHidden = isRoast
        roast.isHidden = !isRoast
        for (b, owns) in [(native, !isRoast), (roast, isRoast)] {
            b.keyEquivalent = owns ? key : ""
            b.keyEquivalentModifierMask = owns ? mask : []
        }
    }

    /// How many showing buttons of `twins` bind `key` (must be at most one per key).
    public static func owners(of key: String, in twins: [RoastButtonTwin]) -> Int {
        twins.filter { $0.visible.keyEquivalent == key }.count
    }
}

/// The root view of a roast-aware sheet: calls its observer when the effective appearance changes.
open class RoastSheetRoot: ThemedView {
    public var roastObserver: RoastAppearanceObserver?
    open override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        roastObserver?.appearanceChanged()
    }
}

/// The buttons at the foot of a sheet, right-aligned: Cancel as text, then the confirm button. Under a Roast theme they
/// are the Roast buttons (cream primary); otherwise the flat ones. Follows theme and appearance changes by itself.
@MainActor public final class DialogButtonRow: NSStackView {
    public let confirm: RoastButtonTwin
    public let cancel: RoastButtonTwin?
    private var observer: NSObjectProtocol?

    /// - Parameter shortcut: the hint drawn after the confirm title (it must equal the real binding, Return).
    ///   `modifiers`: the modifiers of the confirm binding (⌘ where Return types a new line); `cancelKey`: empty when
    ///   something else already handles Escape.
    public init(confirm title: String, cancel cancelTitle: String? = "Cancel", shortcut: String? = nil,
                modifiers: NSEvent.ModifierFlags = [], cancelKey: String = "\u{1b}",
                target: AnyObject?, confirmAction: Selector, cancelAction: Selector? = nil) {
        confirm = RoastButtonTwin(native: FlatButton(title: title, style: .primary, target: nil, action: nil),
                                  kind: .primary(shortcut: shortcut), title: title, key: "\r", modifiers: modifiers,
                                  target: target, action: confirmAction)
        cancel = cancelTitle.map {
            RoastButtonTwin(native: FlatButton(title: $0, style: .secondary, target: nil, action: nil),
                            kind: .text(quiet: false), title: $0, key: cancelKey, target: target, action: cancelAction)
        }
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = 8
        translatesAutoresizingMaskIntoConstraints = false
        for v in (cancel?.views ?? []) + confirm.views { addArrangedSubview(v) }
        observer = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }
    @available(*, unavailable) public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    public var visibleButtons: [NSButton] { [cancel?.visible, confirm.visible].compactMap { $0 } }

    private func refresh() {
        let isRoast = IconCatalog.isRoast(for: self)
        confirm.apply(isRoast: isRoast)
        cancel?.apply(isRoast: isRoast)
    }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
    public override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh() }
}

public extension UI.Font {
    /// The title of a sheet: the heading face under a Roast theme, the semibold UI face otherwise.
    @MainActor static func sheetTitle(for view: NSView) -> NSFont {
        IconCatalog.isRoast(for: view) ? heading(20) : ui(16, .semibold)
    }
}

/// The title of a sheet or a form: keeps `UI.Font.sheetTitle` as the theme and the appearance change.
@MainActor public final class SheetTitleLabel: NSTextField {
    private var observer: NSObjectProtocol?

    public init(_ title: String) {
        super.init(frame: .zero)
        stringValue = title
        isEditable = false; isSelectable = false; isBezeled = false; drawsBackground = false
        lineBreakMode = .byTruncatingTail
        observer = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }
    @available(*, unavailable) public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    private func refresh() {
        font = UI.Font.sheetTitle(for: self)
        textColor = ChromeTheme.current(for: self).text
    }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
}
