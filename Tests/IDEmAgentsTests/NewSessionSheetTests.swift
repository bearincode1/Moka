import XCTest
import AppKit
@testable import IDEmAgents
import IDEmCore

@MainActor
final class NewSessionSheetTests: XCTestCase {
    private let claude = AgentProfile(id: "claude", name: "Claude Code", icon: "sparkles", command: "npx", args: ["-y", "x"])
    private let codex = AgentProfile(id: "codex", name: "Codex", icon: "terminal", command: "codex-acp", args: [])

    func testSheetBuildsRequest() {
        let sel = Attachment.selection(path: "/p/app/User.php", root: "/p", text: "class User {}", startLine: 3, endLine: 9)
        XCTAssertEqual(sel.label, "@app/User.php#L3-9")
        let sheet = NewSessionSheet(profiles: [claude, codex], defaultProfileID: "claude", initialAttachments: [sel], initialPrompt: "Task description")
        sheet.isInstalled = { _ in true }
        sheet.nameText = "  Refactor this  "
        sheet.selectProfile("codex")
        XCTAssertEqual(sheet.request?.isolate, true)
        XCTAssertFalse(sheet.isolationWarningVisible)
        sheet.chooseCurrentWorktree(true)
        XCTAssertEqual(sheet.request, NewSessionRequest(prompt: "Task description", attachments: [sel], profileID: "codex", isolate: false, mode: nil, initialTitle: "Refactor this"))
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
        XCTAssertFalse(sheet.isStartEnabled)
        XCTAssertTrue(sheet.warningText.contains("codex-acp"), sheet.warningText)
        sheet.selectProfile("claude")
        XCTAssertTrue(sheet.isStartEnabled)
    }

    func testAgentPickerShowsEveryAgentWithItsIconAndInstallState() throws {
        let xal = AgentProfile(id: "xal", name: "Xal", icon: "xmark", command: "xal", runner: .xalHeadless)
        let sheet = NewSessionSheet(profiles: [claude, codex, xal], defaultProfileID: "codex", initialAttachments: [])
        sheet.isInstalled = { $0.id != "codex" }
        XCTAssertEqual(sheet.agentNames, ["Claude Code", "Codex", "Xal"])
        XCTAssertEqual(sheet.installedStates, [true, false, true])
        XCTAssertEqual(sheet.selectedAgentName, "Codex")
        XCTAssertFalse(sheet.isStartEnabled)
        sheet.selectProfile("xal")
        XCTAssertEqual(sheet.request?.profileID, "xal")
        XCTAssertTrue(sheet.isStartEnabled)

        // Every agent is a tile with its provider icon, laid out inside the sheet without overlapping.
        let root = sheet.snapshotView
        for _ in 0..<3 { root.layoutSubtreeIfNeeded() }
        let tiles = allViews(root).compactMap { $0 as? AgentTileView }
        XCTAssertEqual(tiles.map(\.profile.id), ["claude", "codex", "xal"])
        XCTAssertTrue(tiles.allSatisfy { allViews($0).contains { $0 is ProviderBadge } }, "each tile shows the agent's icon")
        let picker = try XCTUnwrap(allViews(root).compactMap { $0 as? AgentPickerView }.first)
        XCTAssertEqual(picker.frame.width, 520, "the picker spans the sheet")
        let frames = tiles.map { $0.convert($0.bounds, to: root) }
        for (i, f) in frames.enumerated() {
            XCTAssertTrue(root.bounds.contains(f), "tile \(i) is inside the sheet: \(f)")
            for g in frames.dropFirst(i + 1) { XCTAssertFalse(f.intersects(g), "tiles do not overlap") }
        }
        // The sheet grew to fit the picker: the buttons below it are still inside.
        let start = try XCTUnwrap(allViews(root).compactMap { $0 as? FlatButton }.first { $0.title == "Start" })
        XCTAssertTrue(root.bounds.contains(start.convert(start.bounds, to: root)), "the Start button is not clipped")
        // Clicking a tile picks that agent.
        tiles[0].mouseDown(with: NSEvent())
        XCTAssertEqual(sheet.selectedAgentName, "Claude Code")
    }

    private func allViews(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(allViews) }

    func testSheetSurvivesDroppedReference() {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        var got: NewSessionRequest?
        weak var weakSheet: NewSessionSheet?
        do {
            let sheet = NewSessionSheet(profiles: [claude], defaultProfileID: "claude", initialAttachments: [])
            sheet.isInstalled = { _ in true }
            sheet.onStart = { got = $0 }
            sheet.present(in: win)
            weakSheet = sheet
        }
        XCTAssertNotNil(weakSheet, "presented sheet must be retained")
        NewSessionSheet.presentedSheets.last?.clickStart()
        XCTAssertEqual(got?.prompt, "")
        XCTAssertEqual(got?.profileID, "claude")
    }
}
