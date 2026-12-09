import XCTest
import AppKit
import MokaCore
@testable import MokaAgents

/// Renders the new-session draft, which has no snapshot of its own, for reviewing the look. Asserts nothing about pixels.
@MainActor
final class LookAuditSnapshots: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] != nil,
                          "writes pictures for review and checks nothing: set MOKA_SNAPSHOT_DIR to run it")
    }

    static let variants: [(tag: String, dark: Bool, roast: Bool)] = [("dark-roast", true, true), ("light-roast", false, true), ("moka-dark", true, false)]

    private func settle(_ view: NSView?) {
        for _ in 0..<6 { RunLoop.current.run(until: Date().addingTimeInterval(0.05)); view?.layoutSubtreeIfNeeded() }
    }

    private func shoot(_ view: NSView, _ size: NSSize, dark: Bool, _ name: String) {
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        w.contentView = view
        settle(view)
        ViewSnapshot.write(view, size: size, dark: dark, name: name)
        w.contentView = nil
        w.close()
    }

    /// Presents a sheet on a scratch window and snapshots its content view.
    private func shootSheet(dark: Bool, _ name: String, present: (NSWindow) -> Void) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        present(w)
        settle(w.attachedSheet?.contentView)
        if let sheet = w.attachedSheet, let content = sheet.contentView {
            sheet.appearance = w.appearance
            settle(content)
            ViewSnapshot.write(content, size: content.frame.size, dark: dark, name: name)
            w.endSheet(sheet)
        } else { XCTFail("no sheet for \(name)") }
        w.close()
    }

    func testNewSessionDraft() {
        let profiles = [AgentProfile(id: "claude", name: "Claude Code", icon: "sparkles", command: "npx", args: ["-y", "x"]),
                        AgentProfile(id: "codex", name: "Codex", icon: "terminal", command: "codex-acp", args: [])]
        for v in Self.variants {
            RoastTestTheme.with(dark: v.dark, roast: v.roast) {
                let d = NewSessionDraftView(profiles: profiles, defaultProfileID: "claude", isolationDefault: (true, "Fix login"),
                                            prefill: DraftPrefill())
                d.isInstalled = { _ in true }
                d.projectRoot = "/p"
                shoot(d, NSSize(width: 760, height: 620), dark: v.dark, "audit-agents-newsession-\(v.tag)")
            }
        }
    }
}
