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

    private func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        view.subviews.compactMap { $0 as? T } + view.subviews.flatMap { descendants(type, in: $0) }
    }
}
