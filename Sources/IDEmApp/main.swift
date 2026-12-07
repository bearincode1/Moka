import AppKit
import IDEmCore
import IDEmCodeReview

// `IDEm --review-tools <root> --log <path>`: the AI reviewer's read-only tools over stdio, no window.
if ReviewTools.serveIfRequested() { exit(0) }

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { app.run() }
}
