import XCTest
@testable import MokaCore

/// Where Moka keeps its data: the app's own folders and the per-repo `.moka/` folder.
final class MokaStorageNamesTests: XCTestCase {
    func testSupportFolder() {
        XCTAssertEqual(ProjectStore.shared.baseURL.lastPathComponent, "Moka")
    }

    func testThemesFolder() {
        XCTAssertTrue(ThemeStore.defaultDirectory.path.hasSuffix("Application Support/Moka/themes"), ThemeStore.defaultDirectory.path)
    }

    func testSteeringDirectory() {
        XCTAssertEqual(ProjectInstructions.steeringDirectory, ".moka/steering")
    }

    func testExcludedFolders() {
        XCTAssertTrue(AppSettings().excludedFolders.contains(".moka"))
        XCTAssertFalse(AppSettings().excludedFolders.contains(".idem"))
    }

    func testProjectSettingsFile() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("moka-names-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = ProjectStore(baseURL: tmp.appendingPathComponent("store"))
        let json = Data(#"{"worktreeCopyFiles":["only-this"]}"#.utf8)

        let repo = tmp.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".moka"), withIntermediateDirectories: true)
        try json.write(to: repo.appendingPathComponent(".moka/project.json"))
        XCTAssertEqual(store.loadProjectSettings(root: repo.path).worktreeCopyFiles, ["only-this"])

        let old = tmp.appendingPathComponent("repo2")
        try FileManager.default.createDirectory(at: old.appendingPathComponent(".idem"), withIntermediateDirectories: true)
        try json.write(to: old.appendingPathComponent(".idem/project.json"))
        XCTAssertEqual(store.loadProjectSettings(root: old.path).worktreeCopyFiles, [".env", ".env.local", "auth.json"])

        let fresh = tmp.appendingPathComponent("repo3")
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
        try store.saveProjectSettings(ProjectSettings(), root: fresh.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.appendingPathComponent(".moka/project.json").path))
    }
}
