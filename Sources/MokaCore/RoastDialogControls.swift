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
