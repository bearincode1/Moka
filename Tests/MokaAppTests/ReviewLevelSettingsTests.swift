import XCTest
@testable import MokaApp
import MokaCore
import MokaTasks

@MainActor
final class ReviewLevelSettingsTests: XCTestCase {
    private var root = ""

    private struct DiskFull: LocalizedError { var errorDescription: String? { "The disk is full." } }

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "rls-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: root) }

    func testPickingALevelWritesItToTheProjectFile() throws {
        let store = AppEnvironment.shared.store
        var settings = store.loadProjectSettings(root: root)
        XCTAssertEqual(settings.reviewLevel, .balanced)
        let m = ReviewLevelSettingsModel(projectName: "p", root: root, level: settings.reviewLevel) { [root] level in
            settings.reviewLevel = level
            try store.saveProjectSettings(settings, root: root)
        }
        m.setLevel(.essential)
        XCTAssertEqual(m.level, .essential)
        XCTAssertEqual(store.loadProjectSettings(root: root).reviewLevel, .essential)
        let json = try String(contentsOfFile: root + "/.moka/project.json", encoding: .utf8)
        XCTAssertTrue(json.contains("\"reviewLevel\""), json)
    }

    func testJiraTicketTextIsTheSummaryThenTheDescription() throws {
        func issue(_ json: String) throws -> JiraIssue { try JSONDecoder().decode(JiraIssue.self, from: Data(json.utf8)) }
        let full = try issue(#"{"key":"PAY-7","fields":{"summary":"Refunds round down","description":{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"Round half up."}]}]}}}"#)
        XCTAssertEqual(JiraReviewTicketSource.text(full), "Refunds round down\n\nRound half up.")
        XCTAssertEqual(JiraReviewTicketSource.text(try issue(#"{"key":"PAY-8","fields":{"summary":"Only a title"}}"#)), "Only a title")
        XCTAssertNil(JiraReviewTicketSource.text(try issue(#"{"key":"PAY-9","fields":{}}"#)))
    }

    func testFailedSaveKeepsTheLevelAndSaysWhy() {
        let m = ReviewLevelSettingsModel(projectName: "p", root: root, level: .balanced) { _ in throw DiskFull() }
        m.setLevel(.thorough)
        XCTAssertEqual(m.level, .balanced)
        XCTAssertTrue(m.saveError?.contains("The disk is full.") == true)
    }
}
