import AppKit
import SwiftUI
import MokaCore

/// Roast helpers shared by the SwiftUI dialogs (task editor, welcome window).
@MainActor enum DialogRoast {
    static func isRoast(dark: Bool) -> Bool { RoastStyle.for(ThemeRegistry.shared.resolvedTheme(dark: dark)) != nil }

    /// The heading font under a Roast theme, else nil (the caller keeps today's font).
    static func headingNSFont(dark: Bool, size: CGFloat) -> NSFont? { isRoast(dark: dark) ? UI.Font.heading(size) : nil }

    /// The enamel image for `icon` under a Roast theme, else nil.
    static func enamel(_ icon: ToolIcon, dark: Bool) -> NSImage? { IconCatalog.image(icon, for: ThemeRegistry.shared.resolvedTheme(dark: dark)) }
}

/// A `RoastButton` inside SwiftUI (enable/disable it with `.disabled(_:)`, which SwiftUI applies to the control). Shown only under a Roast theme; the caller keeps today's SwiftUI button otherwise,
/// so exactly one of the two owns the key equivalent.
struct RoastButtonView: NSViewRepresentable {
    let kind: ButtonKind
    let title: String
    var key: String = ""
    var modifiers: NSEvent.ModifierFlags = []
    var leadingImage: NSImage?
    let action: () -> Void

    final class Coordinator: NSObject {
        var action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        @objc func fire() { action() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(action) }

    func makeNSView(context: Context) -> RoastButton {
        let b = RoastButton(kind: kind, title: title, target: context.coordinator, action: #selector(Coordinator.fire))
        b.setContentHuggingPriority(.required, for: .horizontal)
        return b
    }

    func updateNSView(_ b: RoastButton, context: Context) {
        context.coordinator.action = action
        b.title = title
        b.leadingImage = leadingImage
        b.keyEquivalent = key
        b.keyEquivalentModifierMask = modifiers
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: RoastButton, context: Context) -> CGSize? { nsView.intrinsicContentSize }
}

/// Test support: every `NSButton` (RoastButtons included) under a view.
@MainActor func dialogButtons(in view: NSView) -> [NSButton] {
    var found: [NSButton] = []
    func walk(_ v: NSView) { if let b = v as? NSButton { found.append(b) }; v.subviews.forEach(walk) }
    walk(view)
    return found
}
