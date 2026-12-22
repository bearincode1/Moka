import AppKit
import MokaSyntax
import MokaEditor
import MokaGit
import MokaCore

/// Side-by-side diff window with synchronized scrolling and change navigation.
@MainActor public enum DiffWindow {
    private static var open: [DiffWindowController] = []

    public static func show(title: String, leftTitle: String, left: String, rightTitle: String, right: String,
                            language: Language, settings: AppSettings) {
        let c = DiffWindowController(title: title, leftTitle: leftTitle, left: left, rightTitle: rightTitle,
                                     right: right, language: language, settings: settings)
        open.append(c)
        c.onClose = { [weak c] in open.removeAll { $0 === c } }
        c.showWindow(nil)
        c.window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor final class DiffWindowController: NSWindowController, NSWindowDelegate {
    var onClose: (() -> Void)?
    init(title: String, leftTitle: String, left: String, rightTitle: String, right: String,
         language: Language, settings: AppSettings) {
        // The window's title says what is compared; the header names the file.
        let file = title.range(of: ": ").map { String(title[..<$0.lowerBound]) } ?? title
        let diff = FileDiffView(title: file, leftTitle: leftTitle, left: left, rightTitle: rightTitle,
                                right: right, language: language, settings: settings)
        let win = NSWindow(contentRect: diff.frame, styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init(window: win)
        win.title = title
        win.isReleasedWhenClosed = false
        win.contentView = diff
        win.center()
        win.delegate = self
    }
    required init?(coder: NSCoder) { fatalError() }
    func windowWillClose(_ notification: Notification) { onClose?() }
}

