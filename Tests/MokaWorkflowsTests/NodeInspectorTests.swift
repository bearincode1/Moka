import XCTest
import AppKit
import MokaCore
import MokaCodeReview
@testable import MokaWorkflows

@MainActor
final class NodeInspectorTests: XCTestCase {
    private var base: URL!
    private var library: WorkflowLibrary!
    private var projectDir: URL { base.appendingPathComponent("project/.moka/workflows") }
    private var userDir: URL { base.appendingPathComponent("user") }

    private let claude = AgentProfile(id: "claude", name: "Claude Code", icon: "", command: "x")
    private let codex = AgentProfile(id: "codex", name: "Codex", icon: "", command: "x")

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("wf-inspector-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)
        library = WorkflowLibrary(projectRoot: base.appendingPathComponent("project").path, userDirectory: userDir)
    }

    override func tearDown() async throws {
        library.stopWatching()
        try? FileManager.default.removeItem(at: base)
    }

    // MARK: Helpers

    @discardableResult
    private func write(_ nodes: WorkflowNode..., name: String = "mine", inputs: [String: WorkflowInput] = [:]) throws -> URL {
        let url = projectDir.appendingPathComponent("\(name).workflow.json")
        try RecipeCoding.encode(WorkflowRecipe(version: 1, name: name, description: nil, inputs: inputs, steps: nodes))
            .write(to: url)
        return url
    }

    /// Claude Code (opus, sonnet) and Codex; the coder role runs as Claude Code · opus in this project.
    private var agents: InspectorAgents {
        let claude = claude, codex = codex
        return InspectorAgents(profiles: { [claude, codex] },
                               advertisedModels: { $0 == "claude" ? ["opus", "sonnet"] : ["gpt-5"] },
                               roleAgent: { $0 == "coder" ? ResolvedAgent(profileID: "claude", model: "opus", warning: nil) : nil })
    }

    private func editor(_ id: String = "project/mine") throws -> RecipeEditorView {
        library.reload()
        let entry = try XCTUnwrap(library.recipes.first { $0.id == id })
        let lib = library!
        let editor = RecipeEditorView(entry: entry, library: lib, roles: { lib.roles }, agents: agents)
        editor.resolveConflict = { _ in XCTFail("no conflict expected") }
        return editor
    }

    private func select(_ id: String?, in editor: RecipeEditorView) {
        editor.outline.selectedNodeID = id
        editor.outline.onSelect?(id)
    }

    private func node(_ id: String, _ editor: RecipeEditorView) -> WorkflowNode? { editor.recipe.node(id) }

    private struct WrongNode: Error { let id: String }

    /// The step `id`; a missing node or another type fails the test.
    private func stepNode(_ id: String, _ editor: RecipeEditorView,
                          file: StaticString = #filePath, line: UInt = #line) throws -> StepNode {
        guard case .step(let s)? = editor.recipe.node(id) else {
            XCTFail("no step \(id)", file: file, line: line)
            throw WrongNode(id: id)
        }
        return s
    }

    private func loopNode(_ id: String, _ editor: RecipeEditorView,
                          file: StaticString = #filePath, line: UInt = #line) throws -> RepeatNode {
        guard case .loop(let l)? = editor.recipe.node(id) else {
            XCTFail("no repeat \(id)", file: file, line: line)
            throw WrongNode(id: id)
        }
        return l
    }

    private func onDisk(_ url: URL) throws -> WorkflowRecipe { try RecipeCoding.decode(Data(contentsOf: url)) }

    private func window(_ view: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.contentView = view
        return window
    }

    private func key(_ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                         context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false,
                         keyCode: code)!
    }

    private func waitUntil(_ timeout: TimeInterval = 2, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !condition() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    // MARK: Brief

    func testStepFieldsEditNode() throws {
        try write(step("a"), step("b", role: "reviewer"))
        let editor = try editor()
        let inspector = editor.inspector
        select("a", in: editor)
        XCTAssertEqual(inspector.titleText, "step · a")
        XCTAssertEqual(inspector.text("id"), "a")
        XCTAssertEqual(inspector.text("prompt"), "do it")

        inspector.enter("title", "Write the code")
        XCTAssertEqual(node("a", editor)?.title, "Write the code")
        XCTAssertEqual(editor.outline.rowTexts.first, "• Write the code  coder", "the outline follows")
        XCTAssertTrue(editor.hasUnsavedEdits, "saved like any other edit")
        inspector.enter("title", "")
        XCTAssertNil(node("a", editor)?.title, "an empty title is no title")

        // The role picker: every role with its access, and the agent it runs when that is known.
        let roles = inspector.titles("role")
        XCTAssertTrue(roles.contains("coder · write → Claude Code · opus"), "\(roles)")
        XCTAssertTrue(roles.contains("reviewer · read-only"), "\(roles)")
        XCTAssertEqual(inspector.selectedTitle("role"), "coder · write → Claude Code · opus")
        inspector.choose("role", "validator · write")
        XCTAssertEqual(try stepNode("a", editor).role, "validator")

        // Profile and model override.
        XCTAssertEqual(inspector.titles("profile"), ["Role default", "Claude Code", "Codex"])
        XCTAssertFalse(inspector.isEnabled("model"), "no model without a profile")
        inspector.choose("profile", "Claude Code")
        XCTAssertEqual(try stepNode("a", editor).profile, "claude")
        XCTAssertEqual(inspector.modelChoices, ["opus", "sonnet"], "the chosen profile's models")
        XCTAssertTrue(inspector.isEnabled("model"))
        inspector.enter("model", "sonnet")
        XCTAssertEqual(try stepNode("a", editor).model, "sonnet")
        inspector.choose("profile", "Codex")
        XCTAssertEqual(try stepNode("a", editor).profile, "codex")
        XCTAssertNil(try stepNode("a", editor).model, "a model belongs to its profile")
        XCTAssertEqual(inspector.modelChoices, ["gpt-5"])

        // The prompt commits when it loses the focus (here: as if).
        inspector.typeInPrompt(" now")
        XCTAssertEqual(try stepNode("a", editor).prompt, "do it", "not per keystroke")
        inspector.endPromptEditing()
        XCTAssertEqual(try stepNode("a", editor).prompt, "do it now")

        // Artifacts: name + path rows.
        inspector.tap("+ Artifact")
        XCTAssertEqual(try stepNode("a", editor).artifacts, ["artifact-1": "{{run.dir}}/artifact-1.md"])
        inspector.enter("artifact.0.name", "plan")
        inspector.enter("artifact.0.path", "{{run.dir}}/plan.md")
        XCTAssertEqual(try stepNode("a", editor).artifacts, ["plan": "{{run.dir}}/plan.md"])
        inspector.tap("artifact.0.remove")
        XCTAssertEqual(try stepNode("a", editor).artifacts, [:])

        // Checkboxes commit at once.
        inspector.setChecked("continueSession", true)
        inspector.setChecked("captureOutput", false)
        XCTAssertTrue(try stepNode("a", editor).continueSession)
        XCTAssertFalse(try stepNode("a", editor).captureOutput)

        // Every edit is one undoable change of the editor; the file gets them all.
        editor.flushPendingSave()
        let saved = try onDisk(projectDir.appendingPathComponent("mine.workflow.json"))
        XCTAssertEqual(saved.node("a"), editor.recipe.node("a"))
    }

    func testRenameViaIDField() throws {
        try write(step("a"), step("b", prompt: "read {{a.output}} and {{steps.a.output}}"),
                  .loop(RepeatNode(id: "l", steps: [step("x")], maxIterations: 2, stopCondition: .verdict(.passed, of: "x"))))
        let editor = try editor()
        select("a", in: editor)
        editor.inspector.enter("id", "plan")
        XCTAssertNil(node("a", editor))
        XCTAssertNotNil(node("plan", editor))
        XCTAssertEqual(try stepNode("b", editor).prompt, "read {{plan.output}} and {{steps.plan.output}}",
                       "references follow the rename")
        XCTAssertEqual(editor.outline.selectedNodeID, "plan", "the renamed node stays selected")
        XCTAssertEqual(editor.inspector.titleText, "step · plan")
        XCTAssertEqual(editor.inspector.text("id"), "plan")
        XCTAssertEqual(editor.inspector.errorText, "")

        select("x", in: editor)
        editor.inspector.enter("id", "check")
        XCTAssertEqual(try loopNode("l", editor).stopCondition, .verdict(.passed, of: "check"))
    }

    func testDuplicateIDRejectedInline() throws {
        try write(step("a"), step("b"))
        let editor = try editor()
        select("a", in: editor)
        let before = editor.recipe

        editor.inspector.enter("id", "b")
        XCTAssertEqual(editor.recipe, before, "the recipe is unchanged")
        XCTAssertFalse(editor.hasUnsavedEdits)
        XCTAssertEqual(editor.inspector.errorText, "Node id \"b\" is already used.")
        XCTAssertEqual(editor.inspector.text("id"), "b", "the field keeps the typed text")

        editor.inspector.enter("id", "Not Valid")
        XCTAssertEqual(editor.recipe, before)
        XCTAssertTrue(editor.inspector.errorText.hasPrefix("Node id \"Not Valid\" is invalid"), editor.inspector.errorText)
        XCTAssertEqual(editor.inspector.text("id"), "Not Valid")

        // Another field's edit refreshes the inspector without dropping the refused text.
        editor.inspector.enter("title", "A")
        XCTAssertEqual(editor.inspector.text("id"), "Not Valid")

        // Esc puts the id back and clears the message.
        editor.inspector.escape("id")
        XCTAssertEqual(editor.inspector.text("id"), "a")
        XCTAssertEqual(editor.inspector.errorText, "")
    }

    func testInsertReferenceMenuListsOnlyVisible() throws {
        try write(step("a", artifacts: ["plan": "{{run.dir}}/plan.md"]),
                  .loop(RepeatNode(id: "l", steps: [step("b"), step("c")], maxIterations: 2)),
                  step("later"),
                  inputs: ["task": WorkflowInput(kind: .prompt, required: true)])
        let editor = try editor()
        select("b", in: editor)
        let lib = library!
        let visible = RecipeValidator.visibleReferences(in: editor.recipe, at: "b", role: { lib.role($0) })
        XCTAssertEqual(editor.inspector.referenceTitles, visible.map(TemplateRenderer.template))
        XCTAssertEqual(editor.inspector.referenceTitles, [
            "{{task}}", "{{a.output}}", "{{a.verdict}}", "{{artifacts.plan}}", "{{c.output}}", "{{c.verdict}}",
            "{{run.baseCommit}}", "{{run.branch}}", "{{run.dir}}", "{{run.slug}}", "{{project.testCommand}}", "{{loop.iteration}}",
            "{{loop.max}}",
        ])
        XCTAssertFalse(editor.inspector.referenceTitles.contains("{{later.output}}"))

        // Inserted at the caret, replacing the selection, and committed at once.
        editor.inspector.selectPrompt(NSRange(location: 3, length: 2))   // "do |it|"
        editor.inspector.insertReference("{{a.output}}")
        XCTAssertEqual(try stepNode("b", editor).prompt, "do {{a.output}}")
        XCTAssertEqual(editor.inspector.text("prompt"), "do {{a.output}}")

        // Outside the loop there are no loop values.
        select("a", in: editor)
        XCTAssertFalse(editor.inspector.referenceTitles.contains("{{loop.iteration}}"))
        XCTAssertFalse(editor.inspector.referenceTitles.contains("{{a.output}}"), "not itself")
    }

    func testStopConditionEditor() throws {
        try write(.loop(RepeatNode(id: "l", steps: [step("b"), .parallel(ParallelNode(id: "p", branches: [step("q")]))],
                                   maxIterations: 3)),
                  step("after"))
        let editor = try editor()
        select("l", in: editor)
        let inspector = editor.inspector
        XCTAssertEqual(inspector.titleText, "repeat · l")
        XCTAssertEqual(inspector.selectedTitle("stopKind"), "None")
        XCTAssertTrue(inspector.isHidden("verdict") && inspector.isHidden("of") && inspector.isHidden("containsText"))

        inspector.choose("stopKind", "Verdict")
        XCTAssertEqual(try loopNode("l", editor).stopCondition, .verdict(.approved, of: nil))
        XCTAssertFalse(inspector.isHidden("verdict"))
        XCTAssertEqual(inspector.titles("verdict"), ["Approved", "Changes requested", "Passed", "Failed"])
        XCTAssertEqual(inspector.titles("of"), ["Last node of the pass", "b", "p", "q"], "only the body's nodes")
        inspector.choose("verdict", "Passed")
        inspector.choose("of", "b")
        XCTAssertEqual(try loopNode("l", editor).stopCondition, .verdict(.passed, of: "b"))

        inspector.choose("stopKind", "Contains text")
        XCTAssertEqual(try loopNode("l", editor).stopCondition, .containsText("", of: "b"), "the node is kept")
        inspector.enter("containsText", "DONE")
        XCTAssertEqual(try loopNode("l", editor).stopCondition, .containsText("DONE", of: "b"))
        inspector.choose("of", "Last node of the pass")
        XCTAssertEqual(try loopNode("l", editor).stopCondition, .containsText("DONE", of: nil))

        inspector.choose("stopKind", "File check")
        XCTAssertTrue(inspector.isHidden("of"))
        inspector.enter("path", "status.json")
        inspector.enter("jsonPath", "$.complete")
        inspector.enter("value", "true")
        XCTAssertEqual(try loopNode("l", editor).stopCondition,
                       .fileCheck(path: "status.json", jsonPath: "$.complete", value: .bool(true)))
        inspector.enter("value", "done")
        XCTAssertEqual(try loopNode("l", editor).stopCondition,
                       .fileCheck(path: "status.json", jsonPath: "$.complete", value: .string("done")))

        inspector.choose("stopKind", "None")
        XCTAssertNil(try loopNode("l", editor).stopCondition)

        // Max iterations and what happens at the cap.
        inspector.setStepper("maxIterations", 5)
        XCTAssertEqual(try loopNode("l", editor).maxIterations, 5)
        XCTAssertEqual(inspector.text("maxIterations"), "5")
        XCTAssertEqual(inspector.titles("onCap"), ["Pause", "Abort", "Continue"])
        inspector.choose("onCap", "Continue")
        XCTAssertEqual(try loopNode("l", editor).onMaxIterations, .continueRun)
    }

    func testRootInputsEditor() throws {
        try write(step("a"), inputs: ["task": WorkflowInput(kind: .prompt, required: true)])
        let editor = try editor()
        select(nil, in: editor)
        let inspector = editor.inspector
        XCTAssertEqual(inspector.titleText, "Recipe")
        XCTAssertEqual(inspector.text("name"), "mine")
        XCTAssertEqual(inspector.text("input.0.name"), "task")
        XCTAssertEqual(inspector.selectedTitle("input.0.kind"), "prompt")
        XCTAssertTrue(inspector.isChecked("input.0.required"))

        inspector.enter("description", "Does things")
        XCTAssertEqual(editor.recipe.description, "Does things")
        XCTAssertEqual(editor.subtitleText, "Does things")

        inspector.tap("+ Input")
        XCTAssertEqual(editor.recipe.inputs["input-1"], WorkflowInput(kind: .string))
        XCTAssertEqual(inspector.text("input.0.name"), "input-1", "rows sorted by name")
        inspector.enter("input.0.name", "ticket")
        XCTAssertEqual(Set(editor.recipe.inputs.keys), ["task", "ticket"])
        XCTAssertEqual(inspector.text("input.1.name"), "ticket")
        inspector.choose("input.1.kind", "file")
        inspector.setChecked("input.1.required", true)
        inspector.enter("input.1.default", "README.md")
        XCTAssertEqual(editor.recipe.inputs["ticket"], WorkflowInput(kind: .file, required: true, defaultValue: "README.md"))

        // A taken name is refused inline; the field keeps the text until Esc.
        inspector.enter("input.1.name", "task")
        XCTAssertEqual(Set(editor.recipe.inputs.keys), ["task", "ticket"])
        XCTAssertEqual(inspector.errorText, "Input \"task\" already exists.")
        inspector.escape("input.1.name")
        XCTAssertEqual(inspector.text("input.1.name"), "ticket")
        XCTAssertEqual(inspector.errorText, "")

        inspector.tap("input.0.remove")
        XCTAssertEqual(Array(editor.recipe.inputs.keys), ["ticket"])
    }

    func testIssueMarkSelectsNode() throws {
        try write(step("a"), .loop(RepeatNode(id: "l", steps: [step("x", role: "nobody")], maxIterations: 2)))
        let editor = try editor()
        XCTAssertEqual(editor.outline.rowTexts[2], "  ✗ x  nobody", "a red mark on the row with the error")
        XCTAssertEqual(editor.outline.glyphColor(of: "x"), RV.red)
        XCTAssertEqual(editor.outline.tooltip(of: "x"), "Step \"x\" uses unknown role \"nobody\".")
        XCTAssertEqual(editor.outline.rowTexts[0], "• a  coder")
        XCTAssertNil(editor.outline.tooltip(of: "a"))

        editor.outline.setExpanded("l", false)
        select("a", in: editor)
        editor.tapIssue(0)
        XCTAssertEqual(editor.outline.selectedNodeID, "x", "clicking the issue selects the node")
        XCTAssertTrue(editor.outline.isExpanded("l"), "and reveals it")
        XCTAssertEqual(editor.inspector.titleText, "step · x")
        XCTAssertEqual(editor.inspector.issueTexts, ["✗ Step \"x\" uses unknown role \"nobody\"."],
                       "the node's issues at the top of the inspector")
        XCTAssertEqual(editor.inspector.selectedTitle("role"), "nobody (unknown)")

        // Fixing it in the inspector clears the mark.
        editor.inspector.choose("role", "coder · write → Claude Code · opus")
        XCTAssertEqual(editor.outline.rowTexts[2], "  • x  coder")
        XCTAssertEqual(editor.inspector.issueTexts, [])
        XCTAssertEqual(editor.issueTexts, [])
    }

    // MARK: Controller rulings

    func testRecipeNameRenamesTheFile() throws {
        let url = try write(step("a"))
        try write(step("b"), name: "other")
        library.reload()
        let lib = library!
        let store = WorkflowStore(directory: base.appendingPathComponent("store"))
        let runner = makeRunner(store: store, host: FakeSessionHost(workspaceRoot: base.appendingPathComponent("ws")))
        let panel = WorkflowsPanel(runner: runner, library: lib, git: FakeGit())
        panel.agents = agents
        panel.select(recipe: "project/mine")
        let editor = try XCTUnwrap(panel.editor)
        select(nil, in: editor)

        // A taken name: refused inline, nothing moves.
        editor.inspector.enter("name", "other")
        XCTAssertEqual(editor.inspector.errorText, "other.workflow.json already exists")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(editor.inspector.text("name"), "other")
        editor.inspector.escape("name")
        XCTAssertEqual(editor.inspector.text("name"), "mine")

        // Pending edits are saved first; the file moves and the panel shows the renamed recipe.
        editor.inspector.enter("description", "Renamed soon")
        XCTAssertTrue(editor.hasUnsavedEdits)
        editor.inspector.enter("name", "renamed")
        waitUntil { panel.editor?.entry.id == "project/renamed" }
        XCTAssertEqual(panel.editor?.entry.id, "project/renamed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let moved = projectDir.appendingPathComponent("renamed.workflow.json")
        XCTAssertEqual(try onDisk(moved).name, "renamed")
        XCTAssertEqual(try onDisk(moved).description, "Renamed soon")
        XCTAssertEqual(panel.contentTitle, "renamed")
        XCTAssertNil(lib.recipes.first { $0.id == "project/mine" })

        // Invalid names are refused by the library.
        XCTAssertThrowsError(try lib.rename(try XCTUnwrap(lib.recipes.first { $0.id == "project/renamed" }), to: "No Good"))
        XCTAssertThrowsError(try lib.rename(try XCTUnwrap(lib.recipes.first { $0.scope == .builtIn }), to: "x"))
    }

    func testPromptTypingBurstIsOneUndoStep() throws {
        try write(step("a"))
        let editor = try editor()
        let window = window(editor)
        let undo = try XCTUnwrap(editor.undoManager)
        select("a", in: editor)

        editor.inspector.typeInPrompt(" now")
        editor.inspector.typeInPrompt(" please")
        XCTAssertEqual(try stepNode("a", editor).prompt, "do it", "still typing")
        waitUntil { (try? self.stepNode("a", editor).prompt) == "do it now please" }
        XCTAssertEqual(try stepNode("a", editor).prompt, "do it now please", "committed after the pause")
        waitUntil(0.1) { false }   // the run loop closes the undo group

        editor.inspector.typeInPrompt("!")
        waitUntil { (try? self.stepNode("a", editor).prompt) == "do it now please!" }
        waitUntil(0.1) { false }

        undo.undo()
        XCTAssertEqual(try stepNode("a", editor).prompt, "do it now please", "one burst per undo step")
        XCTAssertEqual(editor.inspector.text("prompt"), "do it now please", "the prompt follows the undo")
        undo.undo()
        XCTAssertEqual(try stepNode("a", editor).prompt, "do it")
        window.contentView = nil
    }

    func testRoleDefaultRemovesProfileOverride() throws {
        try write(.step(StepNode(id: "a", role: "coder", prompt: "p", profile: "claude", model: "opus")))
        let editor = try editor()
        select("a", in: editor)
        XCTAssertEqual(editor.inspector.selectedTitle("profile"), "Claude Code")
        XCTAssertEqual(editor.inspector.text("model"), "opus")
        editor.inspector.choose("profile", "Role default")
        XCTAssertNil(try stepNode("a", editor).profile)
        XCTAssertNil(try stepNode("a", editor).model)
        XCTAssertEqual(editor.inspector.text("model"), "")
        XCTAssertFalse(editor.inspector.isEnabled("model"))
        editor.flushPendingSave()
        let text = try String(contentsOf: projectDir.appendingPathComponent("mine.workflow.json"), encoding: .utf8)
        XCTAssertFalse(text.contains("\"profile\""), "the override is gone from the file")
    }

    func testReviseStepOptionsFollowCheckedArtifacts() throws {
        try write(step("spec", artifacts: ["spec": "{{run.dir}}/spec.md"]),
                  step("design", artifacts: ["design": "{{run.dir}}/design.md"]),
                  .approval(ApprovalNode(id: "ok", artifacts: [], reviseStep: "")),
                  step("late", artifacts: ["late": "{{run.dir}}/late.md"]))
        let editor = try editor()
        select("ok", in: editor)
        let inspector = editor.inspector
        XCTAssertEqual(inspector.toggleNames(prefix: "approve."), ["approve.design", "approve.spec"],
                       "artifacts declared by earlier steps only")
        XCTAssertEqual(inspector.titles("reviseStep"), ["None"])

        inspector.setChecked("approve.spec", true)
        guard case .approval(let a1)? = node("ok", editor) else { return XCTFail() }
        XCTAssertEqual(a1.artifacts, ["spec"])
        XCTAssertEqual(inspector.titles("reviseStep"), ["None", "spec"])
        inspector.setChecked("approve.design", true)
        XCTAssertEqual(inspector.titles("reviseStep"), ["None", "spec", "design"])
        inspector.choose("reviseStep", "design")
        inspector.enter("message", "Check both")
        guard case .approval(let a2)? = node("ok", editor) else { return XCTFail() }
        XCTAssertEqual(a2.artifacts, ["spec", "design"])
        XCTAssertEqual(a2.reviseStep, "design")
        XCTAssertEqual(a2.message, "Check both")

        inspector.setChecked("approve.design", false)
        XCTAssertEqual(inspector.titles("reviseStep"), ["None", "spec", "design (declares none)"],
                       "a choice no longer offered stays visible, marked")
        inspector.choose("reviseStep", "None")
        guard case .approval(let a3)? = node("ok", editor) else { return XCTFail() }
        XCTAssertEqual(a3.reviseStep, "")
    }

    func testReviewChecksAndPickiness() throws {
        try write(.command(CommandNode(id: "tests", run: "make test")), .review(ReviewNode(id: "r", role: "reviewer")),
                  .command(CommandNode(id: "after", run: "make")))
        let editor = try editor()
        let inspector = editor.inspector
        select("r", in: editor)
        XCTAssertEqual(inspector.toggleNames(prefix: "check."), ["check.tests"], "only nodes that run before it")
        inspector.setChecked("check.tests", true)
        guard case .review(let r)? = node("r", editor) else { return XCTFail() }
        XCTAssertEqual(r.checks, ["tests"])

        XCTAssertEqual(inspector.titles("level"), ["Project's level", "Essential", "Balanced", "Thorough"])
        XCTAssertEqual(inspector.selectedTitle("level"), "Project's level")
        inspector.choose("level", "Thorough")
        guard case .review(let r2)? = node("r", editor) else { return XCTFail() }
        XCTAssertEqual(r2.level, .thorough)
        inspector.choose("level", "Project's level")
        guard case .review(let r3)? = node("r", editor) else { return XCTFail() }
        XCTAssertNil(r3.level)
    }

    func testStepCommandFields() throws {
        try write(step("t", role: "validator", prompt: "run the tests"))
        let editor = try editor()
        let inspector = editor.inspector
        select("t", in: editor)
        XCTAssertEqual(inspector.text("command"), "")
        XCTAssertEqual(inspector.text("commandTimeout"), "")
        inspector.enter("command", "{{project.testCommand}}")
        inspector.enter("commandTimeout", "1800")
        guard case .step(let s)? = node("t", editor) else { return XCTFail() }
        XCTAssertEqual(s.command, "{{project.testCommand}}")
        XCTAssertEqual(s.commandTimeoutSec, 1800)
        inspector.enter("commandTimeout", "soon")
        XCTAssertEqual(inspector.text("commandTimeout"), "1800", "not a number: put back")
        inspector.enter("commandTimeout", "")
        inspector.enter("command", "  ")
        guard case .step(let s2)? = node("t", editor) else { return XCTFail() }
        XCTAssertNil(s2.command, "empty: the agent runs the step")
        XCTAssertNil(s2.commandTimeoutSec, "empty: the default")
    }

    func testOtherNodeFields() throws {
        try write(.parallel(ParallelNode(id: "p", branches: [.review(ReviewNode(id: "r", role: "reviewer"))])),
                  .command(CommandNode(id: "c", run: "make")))
        let editor = try editor()
        let inspector = editor.inspector

        select("r", in: editor)
        XCTAssertEqual(inspector.toggleNames(prefix: "blocking."),
                       ["blocking.critical", "blocking.high", "blocking.info", "blocking.low", "blocking.medium"])
        XCTAssertTrue(inspector.isChecked("blocking.high"))
        XCTAssertFalse(inspector.isChecked("blocking.low"))
        inspector.setChecked("blocking.medium", false)
        guard case .review(let r)? = node("r", editor) else { return XCTFail() }
        XCTAssertEqual(r.blocking, ["critical", "high"])
        inspector.choose("role", "test-reviewer · read-only")
        guard case .review(let r2)? = node("r", editor) else { return XCTFail() }
        XCTAssertEqual(r2.role, "test-reviewer")

        select("c", in: editor)
        XCTAssertEqual(inspector.text("run"), "make")
        XCTAssertEqual(inspector.text("timeout"), "")
        inspector.enter("run", "swift test")
        inspector.enter("timeout", "120")
        guard case .command(let c)? = node("c", editor) else { return XCTFail() }
        XCTAssertEqual(c.run, "swift test")
        XCTAssertEqual(c.timeoutSec, 120)
        inspector.enter("timeout", "soon")
        XCTAssertEqual(inspector.text("timeout"), "120", "not a number: put back")
        inspector.enter("timeout", "")
        guard case .command(let c2)? = node("c", editor) else { return XCTFail() }
        XCTAssertEqual(c2.timeoutSec, 600, "empty: the default")

        select("p", in: editor)
        XCTAssertEqual(inspector.titles("joinPolicy"), ["all", "allSettled", "any"])
        inspector.choose("joinPolicy", "any")
        guard case .parallel(let p)? = node("p", editor) else { return XCTFail() }
        XCTAssertEqual(p.joinPolicy, .any)
    }

    func testBuiltInInspectorIsReadOnly() throws {
        let editor = try editor("builtIn/investigate")
        select("investigate", in: editor)
        XCTAssertEqual(editor.inspector.text("id"), "investigate", "values are shown")
        XCTAssertFalse(editor.inspector.text("prompt")?.isEmpty ?? true)
        XCTAssertFalse(editor.inspector.controlNames.isEmpty)
        XCTAssertEqual(editor.inspector.enabledControlNames, [], "every control is disabled")
        select(nil, in: editor)
        XCTAssertEqual(editor.inspector.text("name"), "investigate")
        XCTAssertEqual(editor.inspector.enabledControlNames, [])
    }

    func testReturnFocusesInspectorAndEscReturnsToOutline() throws {
        try write(step("a"), step("b"))
        let editor = try editor()
        let window = window(editor)
        select("b", in: editor)
        editor.outline.focus()
        XCTAssertTrue(editor.outline.hasFocus)
        editor.outline.sendKey(key(36, "\r"))
        XCTAssertTrue(editor.inspector.isEditing("id"), "Return moves to the inspector's first field")

        // Typed text, then Esc: put back, and the outline has the focus again.
        let fieldEditor = try XCTUnwrap(window.firstResponder as? NSTextView)
        fieldEditor.insertText("zzz", replacementRange: NSRange(location: 0, length: fieldEditor.string.count))
        fieldEditor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertTrue(editor.outline.hasFocus)
        XCTAssertEqual(editor.recipe.steps.map(\.id), ["a", "b"])
        XCTAssertEqual(editor.inspector.text("id"), "b")

        // Esc on a popup goes back to the outline too.
        editor.outline.sendKey(key(36, "\r"))
        XCTAssertFalse(editor.outline.hasFocus)
        editor.inspector.sendKey(key(53, "\u{1b}"), to: "role")
        XCTAssertTrue(editor.outline.hasFocus)

        // Tab still nests in the outline.
        try write(step("a"), .loop(RepeatNode(id: "l", steps: [], maxIterations: 2)), step("b"))
        editor.reloadFromDisk()
        select("b", in: editor)
        editor.outline.focus()
        editor.outline.sendKey(key(48, "\t"))
        XCTAssertEqual(editor.recipe.node("l")?.children.map(\.id), ["b"])
        window.contentView = nil
    }

    func testExternalReloadKeepsTheFieldBeingEdited() throws {
        let url = try write(step("a"))
        let editor = try editor()
        let window = window(editor)
        select("a", in: editor)
        XCTAssertTrue(editor.inspector.focus("title"))
        let fieldEditor = try XCTUnwrap(window.firstResponder as? NSTextView)
        fieldEditor.insertText("Typing", replacementRange: NSRange(location: 0, length: 0))

        // Someone else changes the prompt: the prompt follows, the title being typed stays, and so does the focus.
        try RecipeCoding.encode(WorkflowRecipe(version: 1, name: "mine", description: nil, inputs: [:],
                                               steps: [step("a", prompt: "theirs")])).write(to: url)
        editor.reloadFromDisk()
        XCTAssertEqual(editor.inspector.text("prompt"), "theirs")
        XCTAssertTrue(editor.inspector.isEditing("title"))
        XCTAssertEqual(fieldEditor.string, "Typing")

        // Ending the edit commits it on top of their change.
        window.makeFirstResponder(nil)
        XCTAssertEqual(node("a", editor)?.title, "Typing")
        XCTAssertEqual(try stepNode("a", editor).prompt, "theirs")
        editor.flushPendingSave()

        // Their title arrives while the user types another: Esc puts back theirs, not the one shown before.
        XCTAssertTrue(editor.inspector.focus("title"))
        let again = try XCTUnwrap(window.firstResponder as? NSTextView)
        again.insertText("Mine", replacementRange: NSRange(location: 0, length: (again.string as NSString).length))
        try RecipeCoding.encode(WorkflowRecipe(version: 1, name: "mine", description: nil, inputs: [:], steps: [
            .step(StepNode(id: "a", title: "Theirs", role: "coder", prompt: "theirs")),
        ])).write(to: url)
        editor.reloadFromDisk()
        XCTAssertEqual(editor.inspector.text("title"), "Mine")
        again.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(editor.inspector.text("title"), "Theirs")
        XCTAssertEqual(node("a", editor)?.title, "Theirs")
        window.contentView = nil
    }

    // MARK: Fix round 1

    func testToolbarActionsCommitTypingFirst() throws {
        try write(step("a"), step("b"))
        let editor = try editor()
        let window = window(editor)
        select("a", in: editor)

        // Typing in a field, then + Step: the text lands in the node it was typed for, then the step is added.
        XCTAssertTrue(editor.inspector.focus("title"))
        let fieldEditor = try XCTUnwrap(window.firstResponder as? NSTextView)
        fieldEditor.insertText("Typed", replacementRange: NSRange(location: 0, length: 0))
        editor.tap("+ Step")
        XCTAssertEqual(node("a", editor)?.title, "Typed")
        XCTAssertEqual(editor.recipe.steps.map(\.id), ["a", "step-1", "b"])
        XCTAssertNil(node("step-1", editor)?.title, "not given to the new node")
        XCTAssertEqual(editor.inspector.text("title"), "")

        // A burst in the prompt, then Duplicate and Run…: committed first, so the copy and the launch have it.
        select("b", in: editor)
        editor.inspector.typeInPrompt(" carefully")
        editor.tap("Duplicate")
        XCTAssertEqual(try stepNode("b", editor).prompt, "do it carefully")
        XCTAssertEqual(try stepNode("b-copy", editor).prompt, "do it carefully")
        XCTAssertEqual(editor.outline.selectedNodeID, "b-copy")
        XCTAssertEqual(editor.inspector.text("prompt"), "do it carefully")
        select("a", in: editor)
        editor.inspector.typeInPrompt(" now")
        var launched: [RecipeEntry] = []
        editor.onRun = { launched.append($0) }
        editor.tap("Run…")
        XCTAssertEqual(launched.count, 1)
        guard case .step(let s)? = launched.first?.recipe?.node("a") else { return XCTFail("no step a launched") }
        XCTAssertEqual(s.prompt, "do it now")
        window.contentView = nil
    }

    func testUndoInThePromptCommitsThePendingBurstFirst() throws {
        try write(step("a"))
        let editor = try editor()
        let window = window(editor)
        select("a", in: editor)
        let prompt = try XCTUnwrap(editor.inspector.promptView)
        let undoItem = NSMenuItem(title: "Undo", action: #selector(PromptTextView.undo(_:)), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: #selector(PromptTextView.redo(_:)), keyEquivalent: "Z")
        XCTAssertFalse(prompt.validateMenuItem(undoItem), "nothing to undo")

        editor.inspector.typeInPrompt(" now")
        XCTAssertTrue(prompt.validateMenuItem(undoItem), "the pending burst can be taken back")
        XCTAssertFalse(prompt.validateMenuItem(redoItem))
        prompt.undo(nil)
        XCTAssertEqual(try stepNode("a", editor).prompt, "do it", "the burst was committed, then undone")
        XCTAssertEqual(editor.inspector.text("prompt"), "do it")
        XCTAssertTrue(prompt.validateMenuItem(redoItem))
        prompt.redo(nil)
        XCTAssertEqual(try stepNode("a", editor).prompt, "do it now")
        XCTAssertEqual(editor.inspector.text("prompt"), "do it now")
        waitUntil(0.1) { false }   // the run loop ends the event's undo grouping as usual

        // Undo with nothing pending undoes the last edit.
        prompt.undo(nil)
        XCTAssertEqual(try stepNode("a", editor).prompt, "do it")
        window.contentView = nil
    }

    func testRenameToABuiltInNameShadowsIt() throws {
        try write(step("a"))
        library.reload()
        let entry = try XCTUnwrap(library.recipes.first { $0.id == "project/mine" })
        let renamed = try library.rename(entry, to: "investigate")
        XCTAssertEqual(renamed.id, "project/investigate")
        library.reload()
        XCTAssertEqual(library.effective(named: "investigate")?.scope, .project, "the project recipe wins")
        XCTAssertEqual(library.recipes.first { $0.id == "builtIn/investigate" }?.isShadowed, true)
    }
}
