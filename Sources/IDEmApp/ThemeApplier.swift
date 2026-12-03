import AppKit
import IDEmCore
import IDEmEditor

/// Re-applies the active theme to everything on screen after the registry changes.
@MainActor enum ThemeApplier {
    /// Walks the view tree of every window (project, detached session, Database, Diff,
    /// Settings, sheets and child windows alike) marking views for redraw and re-applying editor colours.
    /// Does not invalidate: callers change the registry first (which already notifies observers once); editors skip a
    /// re-apply they have already done. `FlatRowView`, buttons and other self-drawing chrome are refreshed only by this sweep.
    static func reapplyAll() {
        var seen = Set<ObjectIdentifier>()
        for window in NSApp.windows { sweep(window, seen: &seen) }
    }

    private static func sweep(_ window: NSWindow, seen: inout Set<ObjectIdentifier>) {
        guard seen.insert(ObjectIdentifier(window)).inserted else { return }
        if let root = window.contentView?.superview ?? window.contentView { visit(root) }   // frame view too: titlebar chrome
        window.invalidateShadow()
        for child in window.childWindows ?? [] { sweep(child, seen: &seen) }
        if let sheet = window.attachedSheet { sweep(sheet, seen: &seen) }
    }

    private static func visit(_ view: NSView) {
        view.needsDisplay = true
        if let editor = view as? CodeEditorView { editor.reapplyTheme() }
        for sub in view.subviews { visit(sub) }
    }
}
