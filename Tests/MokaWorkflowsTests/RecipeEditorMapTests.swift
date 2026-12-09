import XCTest
import AppKit
@testable import MokaWorkflows

@MainActor
final class RecipeEditorMapTests: XCTestCase {
    private var base: URL!
    private var library: WorkflowLibrary!
    private var defaults: UserDefaults!
    private var suite = ""
    private var projectDir: URL { base.appendingPathComponent("project/.moka/workflows") }

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("wf-editor-map-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let userDir = base.appendingPathComponent("user")
        try FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)
        library = WorkflowLibrary(projectRoot: base.appendingPathComponent("project").path, userDirectory: userDir)
        suite = "wf-editor-map-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        library.stopWatching()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: base)
    }

    private func editor(_ nodes: WorkflowNode..., id: String = "project/mine") throws -> RecipeEditorView {
        if !nodes.isEmpty {
            try RecipeCoding.encode(WorkflowRecipe(version: 1, name: "mine", description: nil, inputs: [:], steps: nodes))
                .write(to: projectDir.appendingPathComponent("mine.workflow.json"))
        }
        library.reload()
        let entry = try XCTUnwrap(library.recipes.first { $0.id == id })
        let lib = library!
        return RecipeEditorView(entry: entry, library: lib, roles: { lib.roles }, defaults: defaults)
    }

    func testStartsOnOutline() throws {
        let e = try editor(step("a"), step("b"))
        XCTAssertFalse(e.showsMap)
        XCTAssertTrue(e.map.isHidden)
        XCTAssertFalse(e.outline.isHidden)
        XCTAssertEqual(e.map.nodeIDs, ["a", "b"], "the map is ready behind the outline")
    }

    func testSwitchShowsMapAndRemembers() throws {
        let e = try editor(step("a"))
        e.showsMap = true
        XCTAssertFalse(e.map.isHidden)
        XCTAssertTrue(e.outline.isHidden)
        XCTAssertTrue(defaults.bool(forKey: RecipeEditorView.showsMapKey))
        let again = try editor()
        XCTAssertTrue(again.showsMap)
        XCTAssertFalse(again.map.isHidden)
        again.showsMap = false
        XCTAssertFalse(try editor().showsMap)
    }

    func testMapClickFillsInspector() throws {
        let e = try editor(step("a"), mapLoop("loop", step("b")))
        e.showsMap = true
        e.map.click("b")
        XCTAssertEqual(e.outline.selectedNodeID, "b")
        XCTAssertEqual(e.map.selectedNodeID, "b")
        XCTAssertTrue(e.inspectorText.contains("b"))
        XCTAssertTrue(e.isEnabled("Delete"))
    }

    func testOutlineSelectionHighlightsMap() throws {
        let e = try editor(step("a"), step("b"))
        e.outline.selectedNodeID = "b"
        e.showsMap = true
        XCTAssertEqual(e.map.selectedNodeID, "b")
    }

    func testToolbarWorksOnMap() throws {
        let e = try editor(step("a"))
        e.showsMap = true
        e.map.click("a")
        e.tap("+ Step")
        XCTAssertEqual(e.recipe.steps.count, 2)
        XCTAssertEqual(e.map.nodeIDs.count, 2)
        XCTAssertEqual(e.map.selectedNodeID, e.outline.selectedNodeID)
        XCTAssertNotEqual(e.map.selectedNodeID, "a", "the new step is selected")
        e.map.click("a")
        e.tap("Wrap in Loop")
        XCTAssertEqual(e.map.layoutForTesting.blocks.first?.kind, .loop)
    }

    func testDeleteOnMapMovesSelection() throws {
        let e = try editor(step("a"), step("b"), step("c"))
        e.showsMap = true
        e.map.click("b")
        e.tap("Delete")
        XCTAssertEqual(e.map.nodeIDs, ["a", "c"])
        XCTAssertNotNil(e.map.selectedNodeID)
        XCTAssertEqual(e.map.selectedNodeID, e.outline.selectedNodeID)
    }

    func testIssueDotAndFooterClick() throws {
        let e = try editor(step("a", role: "nobody"), step("b"))
        e.showsMap = true
        XCTAssertEqual(e.map.content(of: "a")?.issue, .error)
        XCTAssertNil(e.map.content(of: "b")?.issue)
        e.tapIssue(0)
        XCTAssertEqual(e.map.selectedNodeID, "a")
        XCTAssertEqual(e.outline.selectedNodeID, "a")
    }

    func testBuiltInShowsMapReadOnly() throws {
        library.reload()
        let id = try XCTUnwrap(library.recipes.first { $0.scope == .builtIn && $0.name == "feature-pipeline" }?.id)
        let e = try editor(id: id)
        e.showsMap = true
        XCTAssertFalse(e.map.isHidden)
        XCTAssertTrue(e.map.nodeIDs.contains("code-loop"))
        e.map.click("implement")
        XCTAssertEqual(e.outline.selectedNodeID, "implement")
        XCTAssertFalse(e.toolbarTitles.contains("Delete"))
    }

    func testMapFillsThePaneUnderTheHeader() throws {
        let e = try editor(step("a"), step("b"))
        e.showsMap = true
        e.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        e.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(e.map.frame.height, 400, "the map takes the outline's room, whatever its picture needs")
    }

    func testUnparsedRecipeHasNoMap() throws {
        try Data("{ nope".utf8).write(to: projectDir.appendingPathComponent("mine.workflow.json"))
        defaults.set(true, forKey: RecipeEditorView.showsMapKey)
        let e = try editor()
        XCTAssertTrue(e.map.isHidden)
        XCTAssertFalse(e.outline.isHidden)
    }
}
