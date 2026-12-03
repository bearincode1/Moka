import XCTest
@testable import IDEmCore

final class SwiftSupportTests: XCTestCase {
    func testSettingsDecodeWithoutSwiftKey() throws {
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"fontSize": 15, "phpServer": {"executable":"phpactor","arguments":["language-server"]}}"#.utf8))
        XCTAssertEqual(s.swiftServer, .sourcekit)
        XCTAssertEqual(s.swiftServer.executable, "sourcekit-lsp")
        XCTAssertEqual(s.phpServer, .phpactor)
        let bad = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"swiftServer": 5}"#.utf8))
        XCTAssertEqual(bad.swiftServer, .sourcekit)
        let custom = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"swiftServer": {"executable":"/x/sourcekit-lsp","arguments":["-v"]}}"#.utf8))
        XCTAssertEqual(custom.swiftServer.executable, "/x/sourcekit-lsp")
    }

    func testPluginDefaults() {
        XCTAssertTrue(AppSettings().isEnabled(.swiftIntelligence))
        XCTAssertEqual(PluginID.swiftIntelligence.title, "Swift Intelligence")
        XCTAssertTrue(PluginID.swiftIntelligence.summary.contains("sourcekit-lsp"))
        let rt = try? JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(AppSettings()))
        XCTAssertEqual(rt, AppSettings())
    }
}

final class SwiftPluginMigrationTests: XCTestCase {
    func testOldExplicitPluginListGetsSwiftOnce() throws {
        let old = #"{"enabledPlugins": ["diagnostics"], "agentsPluginMigrated": true}"#
        var s = try JSONDecoder().decode(AppSettings.self, from: Data(old.utf8))
        XCTAssertTrue(s.isEnabled(.swiftIntelligence))
        XCTAssertTrue(s.swiftPluginMigrated)
        s.enabledPlugins.remove(.swiftIntelligence)
        let again = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        XCTAssertFalse(again.isEnabled(.swiftIntelligence))
    }
}
