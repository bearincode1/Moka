import XCTest
@testable import MokaApp
import MokaCore

@MainActor
final class TestCommandSettingsTests: XCTestCase {
    private var root = ""

    private struct DiskFull: LocalizedError { var errorDescription: String? { "The disk is full." } }

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "tcs-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: root) }

    private func model(command: String? = nil, save: @escaping (String?) throws -> Void = { _ in }) -> TestCommandSettingsModel {
        TestCommandSettingsModel(projectName: "p", root: root, command: command, save: save)
    }

    func testSettingACommandWritesItToTheProjectFile() throws {
        let store = AppEnvironment.shared.store
        var settings = store.loadProjectSettings(root: root)
        let m = model { [root] command in
            settings.testCommand = command
            try store.saveProjectSettings(settings, root: root)
        }
        m.setCommand("  swift build && swift test ")
        XCTAssertEqual(m.command, "swift build && swift test")
        XCTAssertEqual(store.loadProjectSettings(root: root).testCommand, "swift build && swift test")
        m.setCommand("   ")
        XCTAssertEqual(m.command, "")
        XCTAssertNil(store.loadProjectSettings(root: root).testCommand, "empty: the validator agent runs the tests")
    }

    func testTheSuggestionIsOnlyOfferedUntilAccepted() throws {
        try "// swift-tools-version:5.9".write(toFile: root + "/Package.swift", atomically: true, encoding: .utf8)
        var saved: [String?] = []
        let m = model { saved.append($0) }
        XCTAssertEqual(m.suggestion, "swift build && swift test")
        XCTAssertEqual(m.command, "")
        XCTAssertTrue(saved.isEmpty, "nothing is saved until the user accepts")
        m.useSuggestion()
        XCTAssertEqual(saved, ["swift build && swift test"])
        XCTAssertEqual(m.command, "swift build && swift test")
        XCTAssertNil(m.offeredSuggestion, "no offer once it is the command")
    }

    func testNoSuggestionForAnUnknownProject() {
        XCTAssertNil(model().suggestion)
        XCTAssertNil(model().offeredSuggestion)
    }

    func testFailedSaveKeepsTheCommandAndSaysWhy() {
        let m = model(command: "make test") { _ in throw DiskFull() }
        m.setCommand("make check")
        XCTAssertEqual(m.command, "make test")
        XCTAssertTrue(m.saveError?.contains("The disk is full.") == true)
    }

    func testCaption() {
        XCTAssertEqual(TestCommandSettingsModel.caption,
                       "Recipes run this in the run's worktree instead of asking an agent to run the tests. Empty: the validator agent runs them.")
    }
}
