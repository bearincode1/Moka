import XCTest
@testable import IDEmApp
import IDEmCore

@MainActor
final class ProjectInstructionsSettingsTests: XCTestCase {
    private var root = ""
    private var saved: [Bool] = []
    private var failure: Error?

    private struct DiskFull: LocalizedError { var errorDescription: String? { "The disk is full." } }

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "pis-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root + "/.idem/steering", withIntermediateDirectories: true)
        saved = []
        failure = nil
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: root) }

    private func make(enabled: Bool = true) -> ProjectInstructionsSettingsModel {
        ProjectInstructionsSettingsModel(projectName: "p", root: root, enabled: enabled, save: { [unowned self] on in
            if let failure = self.failure { throw failure }
            self.saved.append(on)
        })
    }

    func testModelListsFoundFilesWithModesAndSavesSwitch() throws {
        try "Use Pest.".write(toFile: root + "/AGENTS.md", atomically: true, encoding: .utf8)
        try "---\ninclusion: fileMatch\nfileMatchPattern: \"app/**\"\n---\nModels"
            .write(toFile: root + "/.idem/steering/m.md", atomically: true, encoding: .utf8)
        try "---\ninclusion: manual\n---\nB".write(toFile: root + "/.idem/steering/bad.md", atomically: true, encoding: .utf8)
        let m = make()
        XCTAssertEqual(m.found.map(\.path), ["AGENTS.md", ".idem/steering/m.md"])
        XCTAssertEqual(m.found.map(\.mode), ["bridged", "fileMatch: app/**"])
        XCTAssertEqual(m.warnings.count, 1)
        XCTAssertTrue(m.enabled)
        m.setEnabled(false)
        XCTAssertEqual(saved, [false])
        XCTAssertFalse(m.enabled)
    }

    func testFailedSaveKeepsTheSwitchAndSaysWhy() {
        let m = make()
        failure = DiskFull()
        m.setEnabled(false)
        XCTAssertTrue(m.enabled)
        XCTAssertTrue(m.saveError?.contains("The disk is full.") == true)
    }

    func testAlwaysSteeringFileShowsAlways() throws {
        try "Plain rule".write(toFile: root + "/.idem/steering/a.md", atomically: true, encoding: .utf8)
        XCTAssertEqual(make().found.map(\.mode), ["always"])
    }
}
