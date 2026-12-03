import XCTest
import AppKit
@testable import IDEmAgents
import IDEmCore

@MainActor
final class NewSessionSheetTests: XCTestCase {
    private let claude = AgentProfile(id: "claude", name: "Claude Code", icon: "sparkles", command: "npx", args: ["-y", "x"])
    private let codex = AgentProfile(id: "codex", name: "Codex", icon: "terminal", command: "codex-acp", args: [])
    private let xal = AgentProfile(id: "xal", name: "Xal", icon: "terminal", command: "xal", runner: .xalHeadless)

    func testSheetBuildsRequest() {
        let sel = Attachment.selection(path: "/p/app/User.php", root: "/p", text: "class User {}", startLine: 3, endLine: 9)
        XCTAssertEqual(sel.label, "@app/User.php#L3-9")
        let sheet = NewSessionSheet(profiles: [claude, codex], defaultProfileID: "claude", initialAttachments: [sel])
        sheet.isInstalled = { _ in true }
        sheet.promptText = "  Refactor this  "
        sheet.selectProfile("codex")
        XCTAssertEqual(sheet.request?.isolate, true)
        XCTAssertFalse(sheet.isolationWarningVisible)
        sheet.chooseCurrentWorktree(true)
        XCTAssertEqual(sheet.request, NewSessionRequest(prompt: "Refactor this", attachments: [sel], profileID: "codex", isolate: false, mode: nil))
        XCTAssertTrue(sheet.isolationWarningVisible)
        XCTAssertTrue(sheet.isolationCaptionText.contains("current branch"))
        XCTAssertTrue(sheet.isolationWarningText.contains("edit your working copy"))
        XCTAssertTrue(sheet.isolationWarningText.contains("your own edits"))
        sheet.chooseCurrentWorktree(false)
        XCTAssertEqual(sheet.request?.isolate, true)
        XCTAssertFalse(sheet.isolationWarningVisible)
        if case .resource(let uri, let text, _) = sel.block {
            XCTAssertEqual(uri, "file:///p/app/User.php"); XCTAssertEqual(text, "class User {}")
        } else { XCTFail("selection must be a resource block") }
        if case .resourceLink(let uri, _) = Attachment.symbol(name: "save", path: "/p/a.php", line: 12).block {
            XCTAssertEqual(uri, "file:///p/a.php#L12")
        } else { XCTFail("symbol must be a resource_link") }
    }

    func testNewSessionSheetSnapshot() {
        _ = NSApplication.shared
        let sel = Attachment.selection(path: "/p/app/User.php", root: "/p", text: "class User {}", startLine: 3, endLine: 9)
        let sheet = NewSessionSheet(profiles: [claude, codex], defaultProfileID: "claude", initialAttachments: [sel], initialPrompt: "Refactor the User model to use typed properties")
        sheet.isInstalled = { _ in true }
        let v = sheet.snapshotView
        let win = NSWindow(contentRect: v.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        _ = win
        snapshotSheet(v, "sheet-newsession")
    }

    func snapshotSheet(_ v: NSView, _ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["IDEM_SNAPSHOT_DIR"] else { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for dark in [false, true] {
            let ap = NSAppearance(named: dark ? .darkAqua : .aqua)
            v.window?.appearance = ap; v.appearance = ap
            v.layoutSubtreeIfNeeded(); v.displayIfNeeded()
            guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/\(name)\(dark ? "-dark" : "").png"))
        }
        v.window?.appearance = nil; v.appearance = nil
    }

    func testMissingExecutableDisablesStart() {
        let sheet = NewSessionSheet(profiles: [claude, codex], defaultProfileID: "codex", initialAttachments: [])
        sheet.isInstalled = { $0.id != "codex" }
        sheet.promptText = "do it"
        XCTAssertFalse(sheet.isStartEnabled)
        XCTAssertTrue(sheet.warningText.contains("codex-acp"), sheet.warningText)
        sheet.selectProfile("claude")
        XCTAssertTrue(sheet.isStartEnabled)
        sheet.promptText = "   "
        XCTAssertFalse(sheet.isStartEnabled, "an empty prompt cannot start")
    }

    func testXalRequestCarriesOptionalProviderAndModel() {
        let sheet = NewSessionSheet(profiles: [codex, xal], defaultProfileID: "xal", initialAttachments: [])
        sheet.isInstalled = { _ in true }
        sheet.promptText = "Explain this project"
        sheet.xalProviderText = "  anthropic "
        sheet.xalModelText = " claude-sonnet-4-5 "
        XCTAssertTrue(sheet.xalOptionsVisible)
        XCTAssertEqual(sheet.request?.provider, "anthropic")
        XCTAssertEqual(sheet.request?.model, "claude-sonnet-4-5")
        sheet.selectProfile("codex")
        XCTAssertFalse(sheet.xalOptionsVisible)
        XCTAssertNil(sheet.request?.provider)
        XCTAssertNil(sheet.request?.model)
    }

    func testSheetSurvivesDroppedReference() {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        var got: NewSessionRequest?
        weak var weakSheet: NewSessionSheet?
        do {
            let sheet = NewSessionSheet(profiles: [claude], defaultProfileID: "claude", initialAttachments: [])
            sheet.isInstalled = { _ in true }
            sheet.onStart = { got = $0 }
            sheet.promptText = "go"
            sheet.present(in: win)
            weakSheet = sheet
        }
        XCTAssertNotNil(weakSheet, "presented sheet must be retained")
        NewSessionSheet.presentedSheets.last?.clickStart()
        XCTAssertEqual(got?.prompt, "go")
        XCTAssertEqual(got?.profileID, "claude")
    }
}
