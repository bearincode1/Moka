import AppKit
import IDEmCore
import IDEmEditor

/// Installs or removes a behind-window `NSVisualEffectView` under a window's content and makes the chrome translucent.
/// With material `none` the window is exactly as before: opaque, original content view, opaque fills.
@MainActor
final class WindowVibrancy {
    private weak var window: NSWindow?
    private let content: NSView
    private let translucent: [ThemedView]
    private var effect: NSVisualEffectView?

    init(window: NSWindow, content: NSView, translucent: [ThemedView]) {
        self.window = window; self.content = content; self.translucent = translucent
    }

    static func material(_ name: String) -> NSVisualEffectView.Material? {
        switch name {
        case "sidebar": .sidebar
        case "underWindow": .underWindowBackground
        case "headerView": .headerView
        case "popover": .popover
        default: nil
        }
    }

    /// - Parameter opaqueBackground: the window background to use when no material is set.
    func apply(_ style: ThemeStyle, opaqueBackground: NSColor) {
        guard let window else { return }
        guard let material = Self.material(style.material) else {
            if let effect {
                content.removeFromSuperview()
                window.contentView = content
                effect.removeFromSuperview()
                self.effect = nil
            }
            window.isOpaque = true
            window.backgroundColor = opaqueBackground
            for v in translucent { v.fillAlpha = 1 }
            setEditorOpacity(1)
            return
        }
        let fx: NSVisualEffectView
        if let effect { fx = effect } else {
            fx = NSVisualEffectView(frame: content.frame)
            fx.blendingMode = .behindWindow
            fx.state = .followsWindowActiveState
            let responder = window.firstResponder
            content.removeFromSuperview()
            window.contentView = fx
            content.frame = fx.bounds
            content.autoresizingMask = [.width, .height]
            fx.addSubview(content)
            if let responder { window.makeFirstResponder(responder) }
            effect = fx
        }
        fx.material = material
        window.isOpaque = false
        window.backgroundColor = .clear
        for v in translucent { v.fillAlpha = CGFloat(style.chromeOpacity) }
        setEditorOpacity(CGFloat(style.editorOpacity))
    }

    private func setEditorOpacity(_ a: CGFloat) {
        CodeEditorView.defaultBackgroundOpacity = a
        func visit(_ v: NSView) {
            if let e = v as? CodeEditorView { e.backgroundOpacity = a }
            v.subviews.forEach(visit)
        }
        visit(content)
    }
}
