import XCTest
import AppKit
@testable import MokaApp
import MokaCore
import MokaDatabase

@MainActor
final class ConsoleSearchTests: XCTestCase {
    private func make(_ dir: URL, _ name: String, sql: String, age: TimeInterval) throws -> (ConsoleFile, connectionName: String) {
        let url = dir.appendingPathComponent(name + ".sql")
        try sql.write(to: url, atomically: true, encoding: .utf8)
        return (ConsoleFile(connectionID: UUID(), name: name, url: url, database: nil, modified: Date(timeIntervalSinceNow: -age)), "conn")
    }

    private func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("console-search-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d
    }

    func testRankConsolesEmptyQueryReturnsFiveMostRecent() throws {
        let d = try tempDir()
        let all = try (0..<8).map { try make(d, "c\($0)", sql: "select \($0)", age: Double($0) * 10) }
        let r = ConsoleSearch.rankConsoles("", consoles: all.reversed(), limit: 50)
        XCTAssertEqual(r.map(\.0.name), ["c0", "c1", "c2", "c3", "c4"])
    }

    func testRankConsolesNameBeforeContent() throws {
        let d = try tempDir()
        let content = try make(d, "alpha", sql: "select * from revenue", age: 0)
        let named = try make(d, "revenue", sql: "select 1", age: 100)
        let none = try make(d, "other", sql: "select 2", age: 0)
        let r = ConsoleSearch.rankConsoles("rev", consoles: [content, none, named], limit: 10)
        XCTAssertEqual(r.map(\.0.name), ["revenue", "alpha"])
    }

    func testDoubleShiftTrackerFiresOnSecondTap() {
        var t = DoubleShiftTracker()
        func flags(_ f: NSEvent.ModifierFlags, _ ts: TimeInterval) -> NSEvent {
            NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: f, timestamp: ts, windowNumber: 0,
                             context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 56)!
        }
        XCTAssertFalse(t.handle(flags(.shift, 1.0)))
        XCTAssertFalse(t.handle(flags([], 1.05)))
        XCTAssertFalse(t.handle(flags(.shift, 1.1)))
        XCTAssertTrue(t.handle(flags([], 1.15)))
    }
}
