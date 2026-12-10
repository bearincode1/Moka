import XCTest
import AppKit
import MokaCore
@testable import MokaAgents
@testable import MokaDatabase

@MainActor
final class AssistantSessionsTests: XCTestCase {
    private func makeController(_ dir: URL) -> (DatabaseWindowController, ConnectionStore) {
        let store = ConnectionStore(fileURL: dir.appendingPathComponent("db.json"))
        return (DatabaseWindowController.controller(store: store, projectRoot: nil, settings: AppSettings(), title: "Explorer"), store)
    }

    func testAssistantColumnShowsSessionsPanel() async throws {
        _ = NSApplication.shared
        DatabaseWindowController.orderFront = false
        defer { DatabaseWindowController.orderFront = true }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (c, _) = makeController(dir)
        let panel = try XCTUnwrap(c.assistantPanel)
        XCTAssertTrue(panel.conversationsOnly)
        XCTAssertEqual(c.assistantManager?.sessions.map(\.title), ["SQL Assistant"])
        XCTAssertNotNil(panel.selectedSessionID)
        c.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(panel.frame.width, 200)
        await DatabaseWindowController.closeAll()
    }

    func testExistingSQLAssistantSessionIsListed() async throws {
        _ = NSApplication.shared
        DatabaseWindowController.orderFront = false
        defer { DatabaseWindowController.orderFront = true }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (c1, _) = makeController(dir)
        let id = try XCTUnwrap(c1.assistantPanel?.selectedSessionID)
        await DatabaseWindowController.closeAll()
        let (c2, _) = makeController(dir)
        XCTAssertEqual(c2.assistantManager?.sessions.count, 1)
        XCTAssertEqual(c2.assistantPanel?.selectedSessionID, id)
        await DatabaseWindowController.closeAll()
    }

    func testSelectionSuggestionsReachShownSession() async throws {
        _ = NSApplication.shared
        DatabaseWindowController.orderFront = false
        defer { DatabaseWindowController.orderFront = true }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (c, store) = makeController(dir)
        let cfg = ConnectionConfig(name: "offline", kind: .clickhouse, host: "127.0.0.1", port: 1)
        store.upsert(cfg)
        let file = store.consoleFiles.create(connection: cfg.id, database: nil, sql: "SELECT 12;")
        c.panel.openConsoleFile(file)
        let detail = try XCTUnwrap(c.assistantPanel?.detailView)
        c.window?.contentView?.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(descendants(NSTextView.self, in: c.panel).first { $0.string.contains("SELECT 12;") })
        editor.setSelectedRange(NSRange(location: 0, length: 6))
        XCTAssertEqual(detail.suggestions.count, 1)
        await DatabaseWindowController.closeAll()
    }

    private func controllerWithSelection(_ dir: URL) throws -> (DatabaseWindowController, ConnectionStore) {
        let (c, store) = makeController(dir)
        let cfg = ConnectionConfig(name: "offline", kind: .clickhouse, host: "127.0.0.1", port: 1)
        store.upsert(cfg)
        let file = store.consoleFiles.create(connection: cfg.id, database: nil, sql: "SELECT 12;")
        c.panel.openConsoleFile(file)
        c.window?.contentView?.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(descendants(NSTextView.self, in: c.panel).first { $0.string.contains("SELECT 12;") })
        editor.setSelectedRange(NSRange(location: 0, length: 6))
        return (c, store)
    }

    private func isolated(_ body: (URL) async throws -> Void) async throws {
        _ = NSApplication.shared
        DatabaseWindowController.orderFront = false
        defer { DatabaseWindowController.orderFront = true }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await body(dir)
        await DatabaseWindowController.closeAll()
    }

    func testDraftGetsSelectionSuggestion() async throws {
        try await isolated { dir in
            let (c, _) = try controllerWithSelection(dir)
            let agents = try XCTUnwrap(c.assistantPanel)
            agents.newSession()
            XCTAssertEqual(agents.draftViewForTesting?.suggestions.count, 1, "the draft is offered the editor selection")
        }
    }

    func testSettingsChangeReachesNextDraft() async throws {
        try await isolated { dir in
            let (c, _) = makeController(dir)
            var s = AppSettings()
            s.agentProfiles = [AgentProfile(id: "zed", name: "Zed", icon: "x", command: "/usr/bin/env", args: ["true"])]
            s.defaultAgentProfileID = "zed"
            DatabaseWindowController.apply(settings: s)
            let agents = try XCTUnwrap(c.assistantPanel)
            agents.newSession()
            XCTAssertEqual(agents.draftViewForTesting?.agentNames, ["Zed"])
            XCTAssertEqual(agents.draftViewForTesting?.selectedAgentName, "Zed")
        }
    }

    func testSettingsChangeDoesNotReseedOrReplaceDraft() async throws {
        try await isolated { dir in
            let (c, _) = makeController(dir)
            let manager = try XCTUnwrap(c.assistantManager)
            for r in manager.sessions { _ = try await manager.delete(r.id, removeWorktree: false) }
            XCTAssertTrue(manager.sessions.isEmpty)
            DatabaseWindowController.apply(settings: AppSettings())
            XCTAssertTrue(manager.sessions.isEmpty, "an emptied assistant stays empty on a settings change")
            let agents = try XCTUnwrap(c.assistantPanel)
            agents.newSession()
            let draft = try XCTUnwrap(agents.draftViewForTesting)
            DatabaseWindowController.apply(settings: AppSettings())
            XCTAssertTrue(agents.draftViewForTesting === draft)
        }
    }

    func testReopenSelectsMostRecentSession() async throws {
        try await isolated { dir in
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            func chat(_ title: String, age: TimeInterval) -> AgentSessionRecord {
                var r = AgentSessionRecord(title: title, profileID: "claude", worktreePath: dir.path, branch: "", baseBranch: "", status: .idle)
                r.conversationOnly = true; r.readOnly = true
                r.lastActivity = Date().addingTimeInterval(-age)
                return r
            }
            let older = chat("Old", age: 86_400 * 10), newer = chat("Recent", age: 60)
            SessionStore(directory: dir.appendingPathComponent("db").appendingPathExtension("assistant")).save([older, newer].sorted { $0.title < $1.title })
            let (c, _) = makeController(dir)
            XCTAssertEqual(c.assistantManager?.sessions.first?.title, "Old", "precondition: the older one is first in the list")
            XCTAssertEqual(c.assistantPanel?.selectedSessionID, newer.id)
        }
    }

    func testAssistantOffersNoOpenInNewWindow() async throws {
        try await isolated { dir in
            let (c, _) = makeController(dir)
            XCTAssertFalse(c.assistantPanel?.offersOpenInWindowForTesting ?? true)
        }
    }

    private func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        view.subviews.compactMap { $0 as? T } + view.subviews.flatMap { descendants(type, in: $0) }
    }
}
