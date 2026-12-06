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
        XCTAssertEqual(sheet.request, NewSessionRequest(prompt: "Task description", attachments: [sel], profileID: "codex", isolate: false, mode: nil, model: sheet.request?.model, initialTitle: "Refactor this"))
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

        // The agents sit in one pop-up field, each with its badge; the field, the models and the name fit the sheet.
        let root = sheet.snapshotView
        for _ in 0..<3 { root.layoutSubtreeIfNeeded() }
        let popUp = sheet.agentPopUpForTesting
        XCTAssertEqual(popUp.itemArray.map { $0.representedObject as? String }, ["claude", "codex", "xal"])
        XCTAssertTrue(popUp.itemArray.allSatisfy { $0.image != nil }, "each agent shows its badge")
        XCTAssertNotNil(popUp.itemArray[1].attributedTitle, "a missing agent is marked")
        XCTAssertEqual(popUp.frame.height, FieldStyle.height)
        XCTAssertEqual(sheet.nameBoxForTesting.frame.height, FieldStyle.height)
        for v in [popUp, sheet.nameBoxForTesting] as [NSView] {
            XCTAssertTrue(root.bounds.contains(v.convert(v.bounds, to: root)), "\(v) is inside the sheet")
        }
        let start = try XCTUnwrap(allViews(root).compactMap { $0 as? FlatButton }.first { $0.title == "Start" })
        XCTAssertTrue(root.bounds.contains(start.convert(start.bounds, to: root)), "the Start button is not clipped")
        // Choosing an agent in the pop-up picks it.
        popUp.selectItem(at: 0); _ = popUp.target?.perform(popUp.action, with: popUp)
        XCTAssertEqual(sheet.selectedAgentName, "Claude Code")
    }

    func testModelPopUpOffersTheAdvertisedModelsAndLoadsMissingOnes() async {
        let sheet = NewSessionSheet(profiles: [claude, codex], defaultProfileID: "claude", initialAttachments: [])
        sheet.isInstalled = { _ in true }
        sheet.advertisedModels = { $0.id == "claude" ? [AgentConfigChoice(value: "opus", name: "Opus"), AgentConfigChoice(value: "sonnet", name: "Sonnet")] : [] }
        var asked: [String] = []
        sheet.loadModels = { p in asked.append(p.id); return [AgentConfigChoice(value: "gpt-5", name: "GPT-5")] }
        sheet.selectProfile("claude")
        XCTAssertEqual(sheet.modelTitles, ["Default", "Opus", "Sonnet"])
        XCTAssertNil(sheet.request?.model, "Default leaves the choice to the agent")
        sheet.selectModel(title: "Sonnet")
        XCTAssertEqual(sheet.request?.model, "sonnet")
        sheet.selectProfile("codex")
        XCTAssertEqual(sheet.modelTitles, ["Default", "Loading models…"])
        for _ in 0..<20 where sheet.modelTitles.count != 2 || sheet.modelTitles.last == "Loading models…" { await Task.yield() }
        XCTAssertEqual(asked, ["codex"])
        XCTAssertEqual(sheet.modelTitles, ["Default", "GPT-5"])
        sheet.selectModel(title: "GPT-5")
        XCTAssertEqual(sheet.request?.model, "gpt-5")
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
