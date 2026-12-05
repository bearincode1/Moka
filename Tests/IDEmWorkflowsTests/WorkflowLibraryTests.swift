import XCTest
@testable import IDEmWorkflows

@MainActor
final class WorkflowLibraryTests: XCTestCase {
    /// A library over fresh temp project and user directories (returned: library, project recipes dir, user dir).
    private func makeLibrary() throws -> (WorkflowLibrary, URL, URL) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("wf-lib-\(UUID().uuidString)")
        let root = base.appendingPathComponent("project")
        let project = root.appendingPathComponent(".idem/workflows")
        let user = base.appendingPathComponent("user")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        return (WorkflowLibrary(projectRoot: root.path, userDirectory: user), project, user)
    }

    private func write(recipeNamed name: String, description: String? = nil, fileStem: String? = nil, to dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let r = WorkflowRecipe(version: 1, name: name, description: description, inputs: [:], steps: [])
        try RecipeCoding.encode(r).write(to: dir.appendingPathComponent("\(fileStem ?? name).workflow.json"))
    }

    private func write(role: WorkflowRole, to dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(role).write(to: dir.appendingPathComponent("\(role.id).role.json"))
    }

    func testPrecedenceProjectOverUserOverBuiltIn() throws {
        let (lib, project, user) = try makeLibrary()
        try write(recipeNamed: "investigate", description: "user", to: user)
        try write(recipeNamed: "investigate", description: "project", to: project)
        lib.reload()
        XCTAssertEqual(lib.effective(named: "investigate")?.recipe?.description, "project")
        XCTAssertEqual(lib.recipes.filter { $0.name == "investigate" }.map(\.scope), [.project, .user, .builtIn])
        XCTAssertEqual(lib.recipes.filter { $0.name == "investigate" }.map(\.isShadowed), [false, true, true])
    }

    func testInvalidProjectRecipeShowsErrorAndKeepsBuiltIn() throws {
        let (lib, project, _) = try makeLibrary()
        try Data("{ not json".utf8).write(to: project.appendingPathComponent("investigate.workflow.json"))
        lib.reload()
        let entries = lib.recipes.filter { $0.name == "investigate" }
        XCTAssertNotNil(entries.first { $0.scope == .project }?.error)
        XCTAssertEqual(lib.effective(named: "investigate")?.scope, .builtIn)
    }

    func testNameMustMatchFileStem() throws {
        let (lib, project, _) = try makeLibrary()
        try write(recipeNamed: "other", fileStem: "mine", to: project)
        lib.reload()
        XCTAssertNotNil(lib.recipes.first { $0.name == "mine" }?.error)
    }

    func testProjectRoleOverridesBuiltIn() throws {
        let (lib, project, _) = try makeLibrary()
        try write(role: WorkflowRole(id: "coder", name: "Team coder", description: "", access: .write, instructions: "x", profile: nil, model: nil),
                  to: project.appendingPathComponent("roles"))
        lib.reload()
        XCTAssertEqual(lib.role("coder")?.name, "Team coder")
        XCTAssertEqual(lib.roleScope("coder"), .project)
    }

    func testDuplicateToProjectWritesStableFile() throws {
        let (lib, project, _) = try makeLibrary()
        let url = try lib.duplicateToProject(lib.effective(named: "investigate")!, as: "investigate-team")
        XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL, project.standardizedFileURL)
        lib.reload()
        XCTAssertEqual(lib.effective(named: "investigate-team")?.recipe?.name, "investigate-team")
    }

    func testEveryBuiltInRecipeValidates() throws {
        let (lib, _, _) = try makeLibrary()
        XCTAssertFalse(lib.recipes.filter { $0.scope == .builtIn }.isEmpty)
        for e in lib.recipes where e.scope == .builtIn {
            XCTAssertNil(e.error, e.name)
            XCTAssertEqual(RecipeValidator.validate(e.recipe!, role: lib.role).filter { $0.severity == .error }, [], e.name)
        }
    }

    func testWatcherReloadsOnExternalChange() throws {
        let (lib, project, _) = try makeLibrary()
        let changed = expectation(description: "reload")
        changed.assertForOverFulfill = false
        lib.startWatching { changed.fulfill() }
        try write(recipeNamed: "new-one", to: project)
        wait(for: [changed], timeout: 3)
        XCTAssertNotNil(lib.effective(named: "new-one"))
        lib.stopWatching()
    }

    func testNewProjectRecipeRefusesExisting() throws {
        let (lib, _, _) = try makeLibrary()
        _ = try lib.newProjectRecipe(name: "fresh")
        XCTAssertThrowsError(try lib.newProjectRecipe(name: "fresh"))
    }
}
