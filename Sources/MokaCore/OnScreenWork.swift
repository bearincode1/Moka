import AppKit

/// Refreshes a panel only while it can be seen. A refresh asked for while the panel is out of its window (its dock shows
/// another tool) or hidden waits, once, for the panel to come back.
///
/// A panel that was never in a window refreshes at once: it is being set up, or driven by a test.
@MainActor public final class OnScreenWork {
    private unowned let view: NSView
    private var wasInWindow = false
    private var waiting: (() -> Void)?

    public init(_ view: NSView) { self.view = view }

    public var isOffScreen: Bool { wasInWindow && (view.window == nil || view.isHiddenOrHasHiddenAncestor) }

    public func run(_ work: @escaping () -> Void) {
        if isOffScreen { waiting = work } else { waiting = nil; work() }
    }

    /// The panel calls this from `viewDidMoveToWindow` and `viewDidUnhide`.
    public func viewChanged() {
        if view.window != nil { wasInWindow = true }
        guard !isOffScreen, let work = waiting else { return }
        waiting = nil
        work()
    }
}
