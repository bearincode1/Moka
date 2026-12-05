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
    /// Backdrop-sharing containers that draw a glass panel (panel colour at chromeOpacity) while the Roast backdrop shows.
    private let glass: [ThemedView]
    private var effect: NSVisualEffectView?
    private var backdropView: PaintedBackdropView?

    init(window: NSWindow, content: NSView, translucent: [ThemedView], glass: [ThemedView] = []) {
        self.window = window; self.content = content; self.translucent = translucent; self.glass = glass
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

    /// - Parameters:
    ///   - opaqueBackground: the window background to use when no material is set.
    ///   - roast: the built-in Roast extras; its painted backdrop is installed only when no material is set.
    func apply(_ style: ThemeStyle, opaqueBackground: NSColor, roast: RoastStyle?) {
        guard let window else { return }
        let material = Self.material(style.material)
        if roast == nil || material != nil { removeBackdrop() }
        let glassOpacity: CGFloat? = (roast != nil && material == nil) ? CGFloat(style.chromeOpacity) : nil
        for v in glass { v.backdropGlassOpacity = glassOpacity }
        guard let material else {
            if let effect {
                content.removeFromSuperview()
                window.contentView = content
                effect.removeFromSuperview()
                self.effect = nil
            }
            window.isOpaque = true
            window.backgroundColor = opaqueBackground
            if let roast {
                installBackdrop(roast.backdrop)
                for v in translucent { v.fillAlpha = CGFloat(style.chromeOpacity) }
                (content as? ThemedView)?.fillAlpha = 0   // after the loop: the backdrop shows through the content
                setEditorOpacity(CGFloat(style.editorOpacity))
                return
            }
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

    private func installBackdrop(_ recipe: RoastBackdrop) {
        if let backdropView {
            if backdropView.backdrop != recipe { backdropView.backdrop = recipe }
            return
        }
        let v = PaintedBackdropView(backdrop: recipe)
        v.frame = content.bounds
        v.autoresizingMask = [.width, .height]
        content.addSubview(v, positioned: .below, relativeTo: nil)
        backdropView = v
    }

    private func removeBackdrop() {
        backdropView?.removeFromSuperview()
        backdropView = nil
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
