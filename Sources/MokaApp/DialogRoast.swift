import AppKit
import SwiftUI
import MokaCore

/// Roast helpers shared by the SwiftUI dialogs (task editor, welcome window).
@MainActor enum DialogRoast {
    /// The heading font of the dialogs (kept optional for the SwiftUI call sites).
    static func headingNSFont(dark: Bool, size: CGFloat) -> NSFont? { UI.Font.heading(size) }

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

/// The foot of a SwiftUI sheet: Cancel as text and the confirm button as Folio buttons, owning Escape and Return.
struct DialogFooter: View {
    let confirm: String
    var canConfirm = true
    let onConfirm: () -> Void
    let onCancel: () -> Void
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        HStack(spacing: UI.Space.s) {
            Spacer()
            RoastButtonView(kind: .text(quiet: false), title: "Cancel", key: "\u{1b}") { onCancel() }
            RoastButtonView(kind: .primary(shortcut: "↩"), title: confirm, key: "\r") { onConfirm() }
                .disabled(!canConfirm)
        }
    }
}

/// The title and the message at the head of a SwiftUI sheet, in the form kit's faces.
struct DialogHeader: View {
    let title: String
    var message = ""
    @Environment(\.colorScheme) private var scheme
    @State private var themeTick = 0

    private var chrome: ChromeTheme { _ = themeTick; return ThemeRegistry.shared.resolvedChrome(dark: scheme == .dark) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(DialogRoast.headingNSFont(dark: scheme == .dark, size: 20).map { Font($0) } ?? Font(UI.Font.ui(16, .semibold)))
                .foregroundStyle(Color(nsColor: chrome.text))
            if !message.isEmpty {
                Text(message).font(Font(UI.Font.ui(13))).foregroundStyle(Color(nsColor: chrome.secondaryText))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: ThemeRegistry.didChange)) { _ in themeTick += 1 }
    }
}
