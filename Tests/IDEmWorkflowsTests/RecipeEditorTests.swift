import XCTest
import AppKit
@testable import IDEmWorkflows

@MainActor
final class RecipeEditorTests: XCTestCase {
    private var base: URL!
    private var library: WorkflowLibrary!
    private var projectDir: URL { base.appendingPathComponent("project/.idem/workflows") }
    private var userDir: URL { base.appendingPathComponent("user") }

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("wf-editor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)
        library = WorkflowLibrary(projectRoot: base.appendingPathComponent("project").path, userDirectory: userDir)
    }

    override func tearDown() async throws {
        library.stopWatching()
        try? FileManager.default.removeItem(at: base)
    }

    // MARK: Helpers

    /// Writes `nodes` as the recipe `mine` in `dir` and returns its file.
    @discardableResult
    private func write(_ nodes: WorkflowNode..., name: String = "mine", to dir: URL? = nil) throws -> URL {
        let url = (dir ?? projectDir).appendingPathComponent("\(name).workflow.json")
        try RecipeCoding.encode(WorkflowRecipe(version: 1, name: name, description: nil, inputs: [:], steps: nodes))
            .write(to: url)
        return url
    }

    private func editor(_ id: String = "project/mine") throws -> RecipeEditorView {
        library.reload()
        let entry = try XCTUnwrap(library.recipes.first { $0.id == id })
        let lib = library!
        let editor = RecipeEditorView(entry: entry, library: lib, roles: { lib.roles })
        editor.resolveConflict = { _ in XCTFail("no conflict expected") }
        return editor
    }

    private func onDisk(_ url: URL) throws -> WorkflowRecipe { try RecipeCoding.decode(Data(contentsOf: url)) }

    private func ids(_ nodes: [WorkflowNode]) -> [String] { nodes.map(\.id) }

    private func children(_ id: String, _ r: WorkflowRecipe) -> [String] { ids(r.node(id)?.children ?? []) }

    private func key(_ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                         context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false,
                         keyCode: code)!
    }

    private var up: NSEvent { key(126, String(UnicodeScalar(NSUpArrowFunctionKey)!), [.option, .numericPad, .function]) }
    private var down: NSEvent { key(125, String(UnicodeScalar(NSDownArrowFunctionKey)!), [.option, .numericPad, .function]) }
    private var tab: NSEvent { key(48, "\t") }
    private var backtab: NSEvent { key(48, "\u{19}", .shift) }
    private var backspace: NSEvent { key(51, "\u{7f}") }
    private var cmdD: NSEvent { key(2, "d", .command) }

    /// Runs the main run loop until `condition` holds or `timeout` passes.
    private func waitUntil(_ timeout: TimeInterval = 2, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !condition() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    // MARK: Brief

    func testAddStepAfterSelectionAndSaves() throws {
        let url = try write(step("a"), step("b"))
        let editor = try editor()
        XCTAssertFalse(editor.isReadOnly)
        editor.outline.selectedNodeID = "a"
        editor.tap("+ Step")

        XCTAssertEqual(ids(editor.recipe.steps), ["a", "step-1", "b"], "inserted after the selection")
        XCTAssertEqual(editor.outline.selectedNodeID, "step-1", "the new node is selected")
        XCTAssertTrue(editor.hasUnsavedEdits)
        XCTAssertEqual(ids(try onDisk(url).steps), ["a", "b"], "the save is debounced")

        waitUntil { !editor.hasUnsavedEdits }
        XCTAssertFalse(editor.hasUnsavedEdits)
        XCTAssertEqual(ids(try onDisk(url).steps), ["a", "step-1", "b"])
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(text, String(decoding: try RecipeCoding.encode(editor.recipe), as: UTF8.self), "stable formatting")

        // Run… launches the recipe as edited; Open JSON opens its file.
        var launched: [RecipeEntry] = []
        var opened: [URL] = []
        editor.onRun = { launched.append($0) }
        editor.onOpenJSON = { opened.append($0) }
        editor.tap("Run…")
        editor.tap("Open JSON")
        XCTAssertEqual(launched.map { ids($0.recipe?.steps ?? []) }, [["a", "step-1", "b"]])
        XCTAssertEqual(opened, [url])
    }

    func testAddInsideContainer() throws {
        let url = try write(.loop(RepeatNode(id: "l", steps: [step("x")], maxIterations: 3)),
                            .parallel(ParallelNode(id: "p", branches: [step("q", role: "reviewer")])), step("after"))
        let editor = try editor()
        editor.outline.selectedNodeID = "l"
        editor.tap("+ Review")
        XCTAssertEqual(children("l", editor.recipe), ["x", "review-1"], "inside the selected container, at its end")
        XCTAssertEqual(editor.outline.selectedNodeID, "review-1")

        editor.outline.selectedNodeID = "p"
        editor.tap("+ Approval")
        XCTAssertEqual(children("p", editor.recipe), ["q", "approval-1"], "a new branch of the parallel")

        editor.outline.selectedNodeID = nil
        editor.tap("+ Loop")
        XCTAssertEqual(ids(editor.recipe.steps), ["l", "p", "after", "loop-1"], "no selection: at the end")
        editor.tap("+ Parallel")
        XCTAssertEqual(children("loop-1", editor.recipe), ["parallel-1"], "the new loop was selected")
        editor.outline.selectedNodeID = "after"
        editor.tap("+ Command")
        XCTAssertEqual(ids(editor.recipe.steps), ["l", "p", "after", "command-1", "loop-1"])

        // Wrap and unwrap the selection; Duplicate and Delete.
        editor.outline.selectedNodeID = "after"
        editor.tap("Wrap in Loop")
        XCTAssertEqual(ids(editor.recipe.steps), ["l", "p", "loop-2", "command-1", "loop-1"])
        XCTAssertEqual(editor.outline.selectedNodeID, "loop-2")
        editor.tap("Unwrap")
        XCTAssertEqual(ids(editor.recipe.steps), ["l", "p", "after", "command-1", "loop-1"])
        XCTAssertEqual(editor.outline.selectedNodeID, "after")
        editor.tap("Wrap in Parallel")
        XCTAssertEqual(editor.recipe.node("parallel-2")?.children.map(\.id), ["after"])
        editor.tap("Unwrap")
        editor.tap("Duplicate")
        XCTAssertEqual(ids(editor.recipe.steps), ["l", "p", "after", "after-copy", "command-1", "loop-1"])
        XCTAssertEqual(editor.outline.selectedNodeID, "after-copy")
        editor.tap("Delete")
        XCTAssertEqual(ids(editor.recipe.steps), ["l", "p", "after", "command-1", "loop-1"])

        // Errors from an edit leave the recipe alone: a step cannot be unwrapped.
        let before = editor.recipe
        editor.tap("Unwrap")
        XCTAssertEqual(editor.recipe, before)

        editor.flushPendingSave()
        XCTAssertEqual(try onDisk(url), editor.recipe)
    }

    func testKeyboardMoveAndNest() throws {
        try write(step("a"), .loop(RepeatNode(id: "l", steps: [step("x")], maxIterations: 3)), step("b"))
        let editor = try editor()
        let outline = editor.outline
        outline.selectedNodeID = "b"

        outline.sendKey(up)
        XCTAssertEqual(ids(editor.recipe.steps), ["a", "b", "l"], "⌥↑ moves up within the parent")
        XCTAssertEqual(outline.selectedNodeID, "b")
        outline.sendKey(down)
        XCTAssertEqual(ids(editor.recipe.steps), ["a", "l", "b"], "⌥↓ moves down")
        outline.sendKey(down)
        XCTAssertEqual(ids(editor.recipe.steps), ["a", "l", "b"], "already last")

        outline.sendKey(tab)
        XCTAssertEqual(ids(editor.recipe.steps), ["a", "l"], "⇥ nests into the previous sibling container")
        XCTAssertEqual(children("l", editor.recipe), ["x", "b"], "at its end")
        XCTAssertEqual(outline.selectedNodeID, "b")
        outline.sendKey(backtab)
        XCTAssertEqual(ids(editor.recipe.steps), ["a", "l", "b"], "⇧⇥ moves out, right after the parent")
        XCTAssertEqual(children("l", editor.recipe), ["x"])

        outline.selectedNodeID = "l"
        outline.sendKey(tab)
        XCTAssertEqual(ids(editor.recipe.steps), ["a", "l", "b"], "the previous sibling is not a container")
        outline.selectedNodeID = "a"
        outline.sendKey(tab)
        outline.sendKey(backtab)
        XCTAssertEqual(ids(editor.recipe.steps), ["a", "l", "b"], "no previous sibling; already at the root")

        outline.sendKey(cmdD)
        XCTAssertEqual(ids(editor.recipe.steps), ["a", "a-copy", "l", "b"], "⌘D duplicates")
        XCTAssertEqual(outline.selectedNodeID, "a-copy")
        outline.sendKey(backspace)
        XCTAssertEqual(ids(editor.recipe.steps), ["a", "l", "b"], "⌫ deletes")
    }

    func testBuiltInIsReadOnlyWithDuplicate() throws {
        let editor = try editor("builtIn/investigate")
        XCTAssertTrue(editor.isReadOnly)
        XCTAssertTrue(editor.toolbarTitles.contains("Duplicate to project"))
        XCTAssertTrue(editor.toolbarTitles.contains("Run…"))
        for title in ["+ Step", "+ Review", "+ Command", "+ Approval", "+ Loop", "+ Parallel", "Duplicate", "Delete",
                      "Wrap in Loop", "Wrap in Parallel", "Unwrap", "Open JSON"] {
            XCTAssertFalse(editor.toolbarTitles.contains(title), title)
        }
        let before = editor.recipe
        editor.outline.selectedNodeID = "investigate"
        editor.tap("+ Step")
        editor.outline.sendKey(backspace)
        XCTAssertEqual(editor.recipe, before, "no edits")
        XCTAssertFalse(editor.outline.drop("investigate", into: nil, at: 0), "no drag and drop")

        var duplicated: [String] = []
        editor.onDuplicated = { duplicated.append($0) }
        editor.tap("Duplicate to project")
        editor.tap("Duplicate to project")
        library.reload()
        let another = try self.editor("builtIn/investigate")
        another.onDuplicated = { duplicated.append($0) }
        another.tap("Duplicate to project")
        XCTAssertEqual(duplicated, ["project/investigate", "project/investigate-copy", "project/investigate-copy-2"])
        for name in ["investigate", "investigate-copy", "investigate-copy-2"] {
            let copy = try onDisk(projectDir.appendingPathComponent("\(name).workflow.json"))
            XCTAssertEqual(copy.name, name)
            XCTAssertEqual(copy.steps, before.steps)
        }
    }

    func testExternalInvalidEditKeepsTreeAndShowsError() throws {
        let url = try write(step("a"), step("b"))
        let editor = try editor()
        let rows = editor.outline.rowTexts
        try "{ not json".write(to: url, atomically: true, encoding: .utf8)
        editor.reloadFromDisk()
        XCTAssertEqual(editor.outline.rowTexts, rows, "the tree stays")
        XCTAssertEqual(editor.issueTexts.count, 1)
        XCTAssertTrue(editor.issueTexts[0].hasPrefix("✗ "))
        XCTAssertNotEqual(editor.issueTexts[0], "✗ ")

        // With unsaved edits too: no question, the tree stays (and saving ours writes a valid file again).
        editor.outline.selectedNodeID = "b"
        editor.tap("+ Step")
        editor.reloadFromDisk()
        XCTAssertEqual(ids(editor.recipe.steps), ["a", "b", "step-1"])
        editor.flushPendingSave()
        XCTAssertEqual(ids(try onDisk(url).steps), ["a", "b", "step-1"])
        editor.reloadFromDisk()
        XCTAssertEqual(editor.issueTexts, [], "the parse error is gone once the file parses")
    }

    func testExternalValidEditReloads() throws {
        let url = try write(step("a"))
        let editor = try editor()
        try write(step("a"), step("c"))
        editor.reloadFromDisk()
        XCTAssertEqual(ids(editor.recipe.steps), ["a", "c"])
        XCTAssertEqual(editor.outline.rowTexts, ["• a  coder", "• c  coder"])
        XCTAssertFalse(editor.hasUnsavedEdits)
        XCTAssertEqual(ids(try onDisk(url).steps), ["a", "c"], "reloading writes nothing")
    }

    // MARK: Controller additions

    func testOwnWriteDoesNotTriggerTheChangedOnDiskAlert() throws {
        let url = try write(step("a"))
        let editor = try editor()
        var reports = 0
        library.startWatching { reports += 1; editor.reloadFromDisk() }
        editor.outline.selectedNodeID = "a"
        editor.tap("+ Step")
        waitUntil { !editor.hasUnsavedEdits }
        // A second edit is pending while the watcher reports the first save.
        editor.tap("+ Step")
        XCTAssertTrue(editor.hasUnsavedEdits)
        waitUntil(3) { reports >= 2 }
        XCTAssertGreaterThanOrEqual(reports, 2, "the watcher saw both saves")
        XCTAssertEqual(ids(editor.recipe.steps), ["a", "step-1", "step-2"])
        XCTAssertEqual(ids(try onDisk(url).steps), ["a", "step-1", "step-2"])
    }

    func testExternalChangeWithUnsavedEditsAsks() throws {
        let url = try write(step("a"))
        let editor = try editor()
        var asked = 0
        var choice = RecipeEditorView.ConflictChoice.keepMine
        editor.resolveConflict = { done in asked += 1; done(choice) }

        // Keep mine: ours is written at once.
        editor.outline.selectedNodeID = "a"
        editor.tap("+ Step")
        try write(step("a"), step("theirs"))
        editor.reloadFromDisk()
        XCTAssertEqual(asked, 1)
        XCTAssertFalse(editor.hasUnsavedEdits)
        XCTAssertEqual(ids(try onDisk(url).steps), ["a", "step-1"])
        editor.reloadFromDisk()
        XCTAssertEqual(asked, 1, "our own write is not a change")

        // Use the file: the edits are dropped and nothing is written.
        choice = .useFile
        editor.tap("+ Step")
        try write(step("a"), step("theirs"))
        editor.reloadFromDisk()
        XCTAssertEqual(asked, 2)
        XCTAssertFalse(editor.hasUnsavedEdits)
        XCTAssertEqual(ids(editor.recipe.steps), ["a", "theirs"])
        waitUntil(0.5) { false }
        XCTAssertEqual(ids(try onDisk(url).steps), ["a", "theirs"])

        // No unsaved edits: a change reloads without asking.
        try write(step("b"))
        editor.reloadFromDisk()
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(ids(editor.recipe.steps), ["b"])
    }

    func testDropIntoOwnDescendantIsRefused() throws {
        try write(.loop(RepeatNode(id: "l", steps: [.loop(RepeatNode(id: "inner", steps: [step("x")], maxIterations: 2))],
                                   maxIterations: 3)), step("a"))
        let editor = try editor()
        let before = editor.recipe
        XCTAssertFalse(editor.outline.drop("l", into: "inner", at: 0))
        XCTAssertFalse(editor.outline.drop("l", into: "l", at: 0))
        XCTAssertFalse(editor.outline.drop("x", into: "a", at: 0), "a step holds no children")
        XCTAssertEqual(editor.recipe, before)

        XCTAssertTrue(editor.outline.drop("a", into: "inner", at: 0))
        XCTAssertEqual(children("inner", editor.recipe), ["a", "x"])
        XCTAssertEqual(editor.outline.selectedNodeID, "a")
        XCTAssertTrue(editor.outline.drop("a", into: nil, at: 0), "between rows at the root")
        XCTAssertEqual(ids(editor.recipe.steps), ["a", "l"])
        XCTAssertTrue(editor.outline.drop("a", into: nil, at: 2), "the index counts the node itself")
        XCTAssertEqual(ids(editor.recipe.steps), ["l", "a"])
    }

    func testDeleteSelectsNextThenPreviousThenParent() throws {
        try write(.loop(RepeatNode(id: "l", steps: [step("x"), step("y"), step("z")], maxIterations: 3)))
        let editor = try editor()
        editor.outline.selectedNodeID = "y"
        editor.tap("Delete")
        XCTAssertEqual(editor.outline.selectedNodeID, "z", "the next sibling")
        editor.tap("Delete")
        XCTAssertEqual(editor.outline.selectedNodeID, "x", "the previous sibling")
        editor.tap("Delete")
        XCTAssertEqual(editor.outline.selectedNodeID, "l", "the parent")
        editor.tap("Delete")
        XCTAssertNil(editor.outline.selectedNodeID)
        XCTAssertEqual(editor.recipe.steps, [])
    }

    func testUserRecipeIsEditableAndSavedToItsOwnFile() throws {
        let url = try write(step("a"), to: userDir)
        let editor = try editor("user/mine")
        XCTAssertFalse(editor.isReadOnly)
        XCTAssertFalse(editor.toolbarTitles.contains("Duplicate to project"))
        editor.tap("+ Step")
        editor.flushPendingSave()
        XCTAssertEqual(ids(try onDisk(url).steps), ["a", "step-1"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: projectDir.appendingPathComponent("mine.workflow.json").path))
    }

    func testUndoRestoresTheRecipeBeforeTheEdit() throws {
        let url = try write(step("a"), step("b"))
        let editor = try editor()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.contentView = editor
        let undo = try XCTUnwrap(editor.undoManager)
        undo.groupsByEvent = false
        editor.outline.selectedNodeID = "b"
        undo.beginUndoGrouping()
        editor.tap("Delete")
        undo.endUndoGrouping()
        XCTAssertEqual(ids(editor.recipe.steps), ["a"])
        undo.undo()
        XCTAssertEqual(ids(editor.recipe.steps), ["a", "b"])
        XCTAssertEqual(editor.outline.selectedNodeID, "b")
        undo.redo()
        XCTAssertEqual(ids(editor.recipe.steps), ["a"])
        editor.flushPendingSave()
        XCTAssertEqual(ids(try onDisk(url).steps), ["a"], "undo and redo save too")
        window.contentView = nil
    }

    func testValidationMarksIssuesAndBlocksRun() throws {
        try write(step("a", role: "nobody"), step("b"))
        let editor = try editor()
        XCTAssertEqual(editor.outline.rowTexts.first, "✗ a  nobody")
        XCTAssertEqual(editor.issueTexts, ["✗ Step \"a\" uses unknown role \"nobody\"."])
        XCTAssertFalse(editor.isEnabled("Run…"), "an invalid recipe cannot be launched")
        editor.tapIssue(0)
        XCTAssertEqual(editor.outline.selectedNodeID, "a", "clicking an issue selects its node")
        XCTAssertTrue(editor.inspectorText.contains("unknown role"), "the selected node's messages")

        editor.tap("Delete")
        XCTAssertEqual(editor.issueTexts, [])
        XCTAssertTrue(editor.isEnabled("Run…"))
    }
}
