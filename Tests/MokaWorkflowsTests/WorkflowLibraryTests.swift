import XCTest
@testable import MokaWorkflows

@MainActor
final class WorkflowLibraryTests: XCTestCase {
    /// A library over fresh temp project and user directories (returned: library, project recipes dir, user dir).
    private func makeLibrary() throws -> (WorkflowLibrary, URL, URL) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("wf-lib-\(UUID().uuidString)")
        let root = base.appendingPathComponent("project")
        let project = root.appendingPathComponent(".moka/workflows")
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

    func testWatcherFollowsFoldersCreatedAfterItStarted() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("wf-lib-\(UUID().uuidString)")
        let root = base.appendingPathComponent("project")
        let user = base.appendingPathComponent("user")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        let lib = WorkflowLibrary(projectRoot: root.path, userDirectory: user)
        var changes = 0
        var waiting: XCTestExpectation?
        lib.startWatching {
            changes += 1
            waiting?.fulfill()
        }
        defer { lib.stopWatching() }
        func expectChange(_ what: String, _ change: () throws -> Void) rethrows {
            let e = expectation(description: what)
            e.assertForOverFulfill = false
            waiting = e
            try change()
            wait(for: [e], timeout: 3)
            waiting = nil
        }

        // Neither .moka nor the user folder exists yet.
        let project = root.appendingPathComponent(".moka/workflows")
        try expectChange(".moka/workflows created") {
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        }
        try expectChange("roles folder created") {
            try write(role: WorkflowRole(id: "auditor", name: "Auditor", description: "", access: .readOnly, instructions: "x"),
                      to: project.appendingPathComponent("roles"))
        }
        // The role file may land in the same reload as its folder, or the next one.
        for _ in 0..<20 where lib.role("auditor") == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        XCTAssertEqual(lib.role("auditor")?.name, "Auditor")
        try expectChange("recipe added later") { try write(recipeNamed: "later", to: project) }
        XCTAssertNotNil(lib.effective(named: "later"))
        try expectChange("user folder created with a recipe") { try write(recipeNamed: "mine", to: user) }
        for _ in 0..<20 where lib.effective(named: "mine") == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        XCTAssertEqual(lib.effective(named: "mine")?.scope, .user)
        XCTAssertGreaterThan(changes, 0)
    }

    func testWatcherFollowsAReloadDoneByTheApp() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("wf-lib-\(UUID().uuidString)")
        let root = base.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        let lib = WorkflowLibrary(projectRoot: root.path, userDirectory: base.appendingPathComponent("user"))
        var waiting: XCTestExpectation?
        lib.startWatching { waiting?.fulfill() }
        defer { lib.stopWatching() }

        // The app creates the folder (a new recipe) and reloads at once: the watcher follows the new folder.
        let url = try lib.newProjectRecipe(name: "fresh")
        lib.reload()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4)) // let the creation's own reload pass
        let e = expectation(description: "recipe added to the new folder")
        e.assertForOverFulfill = false
        waiting = e
        try write(recipeNamed: "second", to: url.deletingLastPathComponent())
        wait(for: [e], timeout: 3)
        XCTAssertNotNil(lib.effective(named: "second"))
    }

    func testNewProjectRecipeRefusesExisting() throws {
        let (lib, _, _) = try makeLibrary()
        _ = try lib.newProjectRecipe(name: "fresh")
        XCTAssertThrowsError(try lib.newProjectRecipe(name: "fresh"))
    }

    func testDeleteRemovesOnlyTheScopedFileAndTheLowerScopeApplies() throws {
        let (lib, project, user) = try makeLibrary()
        try write(recipeNamed: "investigate", description: "user", to: user)
        try write(recipeNamed: "investigate", description: "project", to: project)
        lib.reload()

        try lib.deleteRecipe(id: "project/investigate")

        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("investigate.workflow.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: user.appendingPathComponent("investigate.workflow.json").path),
                      "only the scope that was asked for loses its file")
        lib.reload()
        XCTAssertEqual(lib.effective(named: "investigate")?.scope, .user, "the user copy applies once the project one is gone")
        XCTAssertEqual(lib.recipes.filter { $0.name == "investigate" }.map(\.isShadowed), [false, true])
    }

    func testDeleteRefusesAFolderThatTookARecipesName() throws {
        let (lib, project, _) = try makeLibrary()
        let folder = project.appendingPathComponent("archive.workflow.json", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let inside = folder.appendingPathComponent("notes.md")
        try Data("keep me".utf8).write(to: inside)
        lib.reload()
        XCTAssertNotNil(lib.recipes.first { $0.id == "project/archive" }?.error, "a folder is listed as an invalid recipe")

        XCTAssertThrowsError(try lib.deleteRecipe(id: "project/archive"))

        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path), "the folder stays")
        XCTAssertEqual(try String(contentsOf: inside, encoding: .utf8), "keep me", "and what is in it")
    }

    func testDeleteRemovesAMalformedRecipeFile() throws {
        let (lib, project, _) = try makeLibrary()
        let url = project.appendingPathComponent("broken.workflow.json")
        try Data("{ not json".utf8).write(to: url)
        lib.reload()
        XCTAssertNotNil(lib.recipes.first { $0.id == "project/broken" }?.error, "a file that does not parse")

        try lib.deleteRecipe(id: "project/broken")

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        lib.reload()
        XCTAssertNil(lib.recipes.first { $0.id == "project/broken" })
    }

    func testDeleteRefusesBuiltInAndMissingRecipes() throws {
        let (lib, project, user) = try makeLibrary()
        try write(recipeNamed: "mine", to: project)
        lib.reload()

        for id in ["builtIn/investigate", "project/gone", "user/mine", "mine"] {
            XCTAssertThrowsError(try lib.deleteRecipe(id: id), id) { error in
                guard case WorkflowLibraryError.notDeletable? = error as? WorkflowLibraryError else {
                    return XCTFail("\(id): \(error)")
                }
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: project.appendingPathComponent("mine.workflow.json").path),
                      "nothing is deleted")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: user.path), [])
    }

    func testProjectRecipeNamesMustBeValidIDs() throws {
        let (lib, project, _) = try makeLibrary()
        let investigate = try XCTUnwrap(lib.effective(named: "investigate"))
        for name in ["../escape", "Bad Name", "", "a/b", "trailing-"] {
            XCTAssertThrowsError(try lib.newProjectRecipe(name: name), name) { error in
                guard case WorkflowLibraryError.invalidName(name)? = error as? WorkflowLibraryError else {
                    return XCTFail("\(name): \(error)")
                }
            }
            XCTAssertThrowsError(try lib.duplicateToProject(investigate, as: name), name)
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: project.path)
        XCTAssertEqual(names, [], "nothing is written")
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.deletingLastPathComponent()
            .appendingPathComponent("escape.workflow.json").path))
    }
}
