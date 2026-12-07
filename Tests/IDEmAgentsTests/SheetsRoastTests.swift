import XCTest
import AppKit
@testable import IDEmAgents
import IDEmCore
import IDEmGitUI

/// The Agents sheets under the Roast themes and today's.
@MainActor
final class SheetsRoastTests: XCTestCase {
    private let claude = AgentProfile(id: "claude", name: "Claude Code", icon: "sparkles", command: "npx", args: ["-y", "x"])
    private let codex = AgentProfile(id: "codex", name: "Codex", icon: "terminal", command: "codex-acp", args: [])

    private func newSession() -> NewSessionSheet {
        let s = NewSessionSheet(profiles: [claude, codex], defaultProfileID: "claude", initialAttachments: [], initialPrompt: "Refactor")
        s.isInstalled = { _ in true }
        return s
    }

    func testNewSessionRoastButtonsAndKeys() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let s = newSession()
                s.refreshRoast()
                let v = s.visibleButtonsForTesting
                XCTAssertTrue(v.allSatisfy { $0 is RoastButton })
                guard let cancel = v[0] as? RoastButton, let start = v[1] as? RoastButton else { return XCTFail() }
                if case .text(let quiet) = cancel.kind { XCTAssertFalse(quiet) } else { XCTFail("cancel must be a plain text button") }
                if case .primary(let sc) = start.kind { XCTAssertEqual(sc, "⌘↩") } else { XCTFail("start must be primary") }
                XCTAssertNotNil(start.leadingImage, "new-session bean")
                XCTAssertEqual(start.keyEquivalent, "\r")
                XCTAssertEqual(start.keyEquivalentModifierMask, [.command])
                XCTAssertEqual(cancel.keyEquivalent, "\u{1b}")
                XCTAssertEqual(s.keyOwnersForTesting.returnKey, 1)
                XCTAssertEqual(s.keyOwnersForTesting.escape, 1)
                let native = s.startTwinForTesting.native
                XCTAssertTrue(native.isHidden); XCTAssertEqual(native.keyEquivalent, "")
                XCTAssertEqual(s.headingFontForTesting.familyName, "Fraunces")
                XCTAssertEqual(s.headingFontForTesting.pointSize, 20)
                XCTAssertTrue(s.isStartEnabled)
            }
        }
    }

    func testNewSessionNonRoastIsUnchanged() {
        RoastTestTheme.with(dark: true, roast: false) {
            let s = newSession()
            s.refreshRoast()
            XCTAssertTrue(s.visibleButtonsForTesting.allSatisfy { $0 is FlatButton })
            XCTAssertEqual(s.startTwinForTesting.native.keyEquivalent, "\r")
            XCTAssertEqual(s.startTwinForTesting.native.keyEquivalentModifierMask, [.command])
            XCTAssertEqual(s.startTwinForTesting.roast.keyEquivalent, "")
            XCTAssertEqual(s.keyOwnersForTesting.returnKey, 1)
            XCTAssertEqual(s.keyOwnersForTesting.escape, 1)
            XCTAssertEqual(s.headingFontForTesting, UI.Font.ui(16, .semibold))
        }
    }

    func testNewSessionFlipsOnABuiltInstance() {
        var s: NewSessionSheet!
        RoastTestTheme.with(dark: true, roast: false) { s = newSession(); s.refreshRoast() }
        RoastTestTheme.with(dark: true, roast: true) {
            s.refreshRoast()
            XCTAssertTrue(s.visibleButtonsForTesting.allSatisfy { $0 is RoastButton })
            XCTAssertEqual(s.keyOwnersForTesting.returnKey, 1)
            XCTAssertEqual(s.headingFontForTesting.familyName, "Fraunces")
        }
        RoastTestTheme.with(dark: true, roast: false) {
            s.refreshRoast()
            XCTAssertTrue(s.visibleButtonsForTesting.allSatisfy { $0 is FlatButton })
            XCTAssertEqual(s.keyOwnersForTesting.returnKey, 1)
            XCTAssertEqual(s.headingFontForTesting, UI.Font.ui(16, .semibold))
        }
    }

    func testNewSessionStartStillWorksUnderRoast() {
        RoastTestTheme.with(dark: true, roast: true) {
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            var got: NewSessionRequest?
            let s = newSession()
            s.onStart = { got = $0 }
            s.present(in: win)
            s.clickStart()
            XCTAssertEqual(got?.profileID, "claude")
        }
    }

    func testNewSessionSnapshots() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let s = newSession()
                s.refreshRoast()
                ViewSnapshot.write(s.snapshotView, size: s.snapshotView.fittingSize, dark: dark, name: "sheet-newsession-\(dark ? "dark" : "light")-roast")
            }
        }
    }

    // MARK: Finish session

    private var finishDirs: [String] = []
    private var finishManagers: [SessionManager] = []
    override func tearDown() async throws {
        for m in finishManagers { m.shutdown() }
        for d in finishDirs { try? FileManager.default.removeItem(atPath: d) }
    }

    private func finishSheet() throws -> FinishSessionSheet {
        let dir = NSTemporaryDirectory() + "roast-finish-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir + "/store", withIntermediateDirectories: true)
        finishDirs.append(dir)
        let m = SessionManager(projectRoot: dir, store: SessionStore(directory: URL(fileURLWithPath: dir + "/store")),
                               settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [claude])
        finishManagers.append(m)
        return FinishSessionSheet(manager: m, sessionID: UUID(), mainWorktree: dir)
    }

    func testFinishRoastButtonsAndKeys() throws {
        for dark in [true, false] {
            try RoastTestTheme.with(dark: dark, roast: true) {
                let s = try finishSheet()
                s.refreshRoast()
                let v = s.visibleButtonsForTesting
                guard let cancel = v[0] as? RoastButton, let finish = v[1] as? RoastButton else { return XCTFail("roast buttons") }
                if case .text(let quiet) = cancel.kind { XCTAssertFalse(quiet) } else { XCTFail() }
                if case .primary(let sc) = finish.kind { XCTAssertNil(sc, "Finish has no real shortcut, so it shows none") } else { XCTFail() }
                XCTAssertEqual(s.finishKeyEquivalent, "", "Return must not push and open a pull request")
                XCTAssertEqual(s.returnOwnersForTesting, 0)
                XCTAssertEqual(s.escapeOwnersForTesting, 1)
                XCTAssertTrue(s.finishTwinForTesting.native.isHidden)
                XCTAssertEqual(s.finishTwinForTesting.native.keyEquivalent, "")
                XCTAssertEqual(s.headingFontForTesting.familyName, "Fraunces")
                XCTAssertEqual(s.headingFontForTesting.pointSize, 20)
            }
        }
    }

    func testFinishNonRoastIsUnchanged() throws {
        try RoastTestTheme.with(dark: false, roast: false) {
            let s = try finishSheet()
            s.refreshRoast()
            XCTAssertTrue(s.visibleButtonsForTesting.allSatisfy { $0 is FlatButton })
            XCTAssertEqual(s.finishKeyEquivalent, "")
            XCTAssertEqual(s.returnOwnersForTesting, 0)
            XCTAssertEqual(s.escapeOwnersForTesting, 1)
            XCTAssertEqual(s.headingFontForTesting, UI.Font.ui(21, .semibold))
        }
    }

    func testFinishFlipsOnABuiltInstanceAndKeepsTitleAndEnabledInSync() throws {
        var s: FinishSessionSheet!
        try RoastTestTheme.with(dark: true, roast: false) { s = try finishSheet(); s.refreshRoast() }
        RoastTestTheme.with(dark: true, roast: true) {
            s.refreshRoast()
            XCTAssertTrue(s.visibleButtonsForTesting.allSatisfy { $0 is RoastButton })
            XCTAssertEqual(s.escapeOwnersForTesting, 1)
            XCTAssertEqual(s.headingFontForTesting.familyName, "Fraunces")
            s.finishTwinForTesting.title = "Discard"
            s.finishTwinForTesting.isEnabled = false
            XCTAssertEqual((s.visibleButtonsForTesting[1] as? RoastButton)?.title, "Discard")
            XCTAssertFalse(s.visibleButtonsForTesting[1].isEnabled)
            XCTAssertFalse(s.finishEnabled)
        }
        RoastTestTheme.with(dark: true, roast: false) {
            s.refreshRoast()
            XCTAssertTrue(s.visibleButtonsForTesting.allSatisfy { $0 is FlatButton })
            XCTAssertEqual(s.visibleButtonsForTesting[1].title, "Discard")
            XCTAssertEqual(s.escapeOwnersForTesting, 1)
        }
    }

    func testFinishSnapshots() async throws {
        let root = canonicalPath(NSTemporaryDirectory() + "roast-fin-\(UUID().uuidString)")
        let repo = root + "/proj"
        finishDirs.append(root)
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/store", withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.com"], ["config", "commit.gpgsign", "false"]] {
            _ = try await Shell.output("git", args, cwd: repo)
        }
        try "hello\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        _ = try await Shell.output("git", ["add", "-A"], cwd: repo)
        _ = try await Shell.output("git", ["commit", "-m", "init"], cwd: repo)
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        let p = AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env", args: ["python3", path, "basic"])
        let m = SessionManager(projectRoot: repo, store: SessionStore(directory: URL(fileURLWithPath: root + "/store")),
                               settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [p])
        finishManagers.append(m)
        let id = try await m.start(title: "Add a file", prompt: "go", attachments: [], profileID: "fake")
        let end = Date().addingTimeInterval(15)
        while m.sessions.first(where: { $0.id == id })?.status != .doneUnreviewed, Date() < end { try await Task.sleep(nanoseconds: 25_000_000) }
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let s = FinishSessionSheet(manager: m, sessionID: id, mainWorktree: repo, backend: MockBackend())
                s.refreshRoast()
                ViewSnapshot.write(s.snapshotView, size: NSSize(width: 560, height: 580), dark: dark, name: "sheet-finish-\(dark ? "dark" : "light")-roast")
            }
        }
    }
}
