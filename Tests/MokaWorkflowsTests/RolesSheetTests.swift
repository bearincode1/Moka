import XCTest
import AppKit
import MokaCore
@testable import MokaWorkflows

@MainActor
final class RolesSheetTests: XCTestCase {
    private var base: URL!
    private var library: WorkflowLibrary!
    private var projectRoot: URL { base.appendingPathComponent("project") }
    private var projectDir: URL { projectRoot.appendingPathComponent(".moka/workflows") }
    private var rolesDir: URL { projectDir.appendingPathComponent("roles") }
    private var userDir: URL { base.appendingPathComponent("user") }

    private let claude = AgentProfile(id: "claude", name: "Claude Code", icon: "", command: "x")
    private let codex = AgentProfile(id: "codex", name: "Codex", icon: "", command: "x")

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("wf-roles-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)
        library = WorkflowLibrary(projectRoot: projectRoot.path, userDirectory: userDir)
    }

    override func tearDown() async throws {
        library.stopWatching()
        try? FileManager.default.removeItem(at: base)
    }

    // MARK: Helpers

    private func sheet(roleSetting: @escaping (String) -> FlowStageChoice? = { _ in nil }) -> RolesSheet {
        let sheet = RolesSheet(library: library, profiles: [claude, codex],
                               advertisedModels: { $0 == "claude" ? ["opus", "sonnet"] : ["gpt-5"] },
                               roleSetting: roleSetting)
        sheet.confirm = { _, _, _, _ in XCTFail("no confirmation expected") }
        sheet.view.frame = NSRect(x: 0, y: 0, width: 760, height: 540)
        sheet.view.layoutSubtreeIfNeeded()
        return sheet
    }

    private func writeProjectRole(_ role: WorkflowRole) throws {
        try FileManager.default.createDirectory(at: rolesDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(role).write(to: rolesDir.appendingPathComponent("\(role.id).role.json"))
        library.reload()
    }

    private func savedRole(_ id: String, in dir: URL? = nil) throws -> WorkflowRole {
        let data = try Data(contentsOf: (dir ?? rolesDir).appendingPathComponent("\(id).role.json"))
        return try JSONDecoder().decode(WorkflowRole.self, from: data)
    }

    private var mine: WorkflowRole {
        WorkflowRole(id: "my-role", name: "Mine", description: "Checks things.", access: .readOnly, instructions: "Check.")
    }

    /// Spins the main run loop until `condition` holds (the library's watcher delivers on the main queue).
    private func waitUntil(_ timeout: TimeInterval = 3, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while !condition() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        return condition()
    }

    // MARK: Brief

    func testCustomizeBuiltInWritesProjectRole() throws {
        let sheet = sheet()
        XCTAssertTrue(sheet.rows.contains("Coder · coder · Built-in"))
        sheet.select("coder")
        XCTAssertFalse(sheet.isEnabled("name"), "built-in roles are read-only")
        XCTAssertFalse(sheet.isEnabled("instructions"))
        XCTAssertEqual(sheet.actionTitles, ["Customize for Project"])

        sheet.tap("Customize for Project")

        let builtIn = try XCTUnwrap(builtInRole("coder"))
        XCTAssertEqual(try savedRole("coder"), builtIn, "the project copy is the built-in role, same id")
        let text = try String(contentsOf: rolesDir.appendingPathComponent("coder.role.json"), encoding: .utf8)
        XCTAssertTrue(text.hasSuffix("}\n"), "stable formatting, trailing newline")
        XCTAssertEqual(library.roleScope("coder"), .project)
        XCTAssertEqual(sheet.selectedRoleID, "coder", "the copy is selected")
        XCTAssertTrue(sheet.rows.contains("Coder · coder · Project"))
        XCTAssertTrue(sheet.isEnabled("name"))
        XCTAssertTrue(sheet.isEnabled("instructions"))
        XCTAssertEqual(sheet.actionTitles, ["Revert to Built-in"])
    }

    func testEditProjectRoleSaves() throws {
        try writeProjectRole(mine)
        let sheet = sheet()
        sheet.select("my-role")
        XCTAssertEqual(sheet.text("name"), "Mine")
        XCTAssertEqual(sheet.titles("profile"), ["Default", "Claude Code", "Codex"])
        XCTAssertFalse(sheet.isEnabled("model"), "no model without a profile")

        sheet.enter("name", "Checker")
        XCTAssertEqual(try savedRole("my-role").name, "Checker")
        XCTAssertTrue(sheet.rows.contains("Checker · my-role · Project"))

        sheet.choose("access", "write")
        XCTAssertEqual(try savedRole("my-role").access, .write, "popups save at once")

        sheet.choose("profile", "Codex")
        XCTAssertEqual(try savedRole("my-role").profile, "codex")
        XCTAssertEqual(sheet.modelChoices, ["gpt-5"])
        XCTAssertTrue(sheet.isEnabled("model"))
        sheet.enter("model", "gpt-5")
        XCTAssertEqual(try savedRole("my-role").model, "gpt-5")

        // Another profile: its own models, so the model goes.
        sheet.choose("profile", "Claude Code")
        let saved = try savedRole("my-role")
        XCTAssertEqual(saved.profile, "claude")
        XCTAssertNil(saved.model)
        XCTAssertEqual(saved.description, "Checks things.", "fields the sheet does not show are kept")

        sheet.choose("profile", "Default")
        XCTAssertNil(try savedRole("my-role").profile)
    }

    func testNewRoleAppearsInPicker() throws {
        let url = projectDir.appendingPathComponent("mine.workflow.json")
        try RecipeCoding.encode(WorkflowRecipe(version: 1, name: "mine", description: nil, inputs: [:],
                                               steps: [step("a", role: "my-checker")])).write(to: url)
        library.reload()
        let panel = WorkflowsPanel(runner: makeRunner(store: WorkflowStore(directory: base.appendingPathComponent("store")),
                                                      host: FakeSessionHost(workspaceRoot: base.appendingPathComponent("ws"))),
                                   library: library, git: FakeGit())
        panel.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        // The app's wiring: a change in the library's folders reloads the panel.
        library.startWatching { [weak panel] in panel?.reloadRecipes() }
        panel.select(recipe: "project/mine")
        let editor = try XCTUnwrap(panel.editor)
        editor.outline.selectedNodeID = "a"
        editor.outline.onSelect?("a")
        XCTAssertTrue(editor.inspector.titles("role").contains("my-checker (unknown)"))
        XCTAssertTrue(editor.issueTexts.contains { $0.contains("my-checker") }, "an unknown role is an error")

        let sheet = sheet()
        sheet.tapNewRole()
        XCTAssertTrue(sheet.isEditingNewRole)
        sheet.createRole("my-checker")

        let saved = try savedRole("my-checker")
        XCTAssertEqual(saved.access, .readOnly)
        XCTAssertEqual(sheet.selectedRoleID, "my-checker")
        XCTAssertFalse(sheet.isEditingNewRole, "the id is fixed once the role exists")
        XCTAssertTrue(sheet.isEnabled("name"))
        XCTAssertTrue(sheet.rows.contains("\(saved.name) · my-checker · Project"))

        XCTAssertTrue(waitUntil { editor.inspector.titles("role").contains("my-checker · read-only") },
                      "the library's change notification refreshes the role picker")
        XCTAssertFalse(editor.issueTexts.contains { $0.contains("my-checker") }, "and the validation")
    }

    // MARK: Scopes

    func testRevertToBuiltInDeletesTheProjectCopyAfterConfirming() throws {
        var coder = try XCTUnwrap(builtInRole("coder"))
        coder.instructions = "Mine."
        try writeProjectRole(coder)
        let sheet = sheet()
        sheet.select("coder")
        XCTAssertEqual(sheet.actionTitles, ["Revert to Built-in"])
        var asked: [String] = []
        var answer = false
        sheet.confirm = { message, _, button, done in asked.append("\(message) [\(button)]"); done(answer) }

        sheet.tap("Revert to Built-in")
        XCTAssertEqual(asked, ["Revert “coder” to the built-in role? [Revert]"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: rolesDir.appendingPathComponent("coder.role.json").path),
                      "cancelled: the copy stays")

        answer = true
        sheet.tap("Revert to Built-in")
        XCTAssertFalse(FileManager.default.fileExists(atPath: rolesDir.appendingPathComponent("coder.role.json").path))
        XCTAssertEqual(library.roleScope("coder"), .builtIn)
        XCTAssertEqual(sheet.selectedRoleID, "coder")
        XCTAssertTrue(sheet.rows.contains("Coder · coder · Built-in"))
        XCTAssertEqual(sheet.text("instructions"), builtInRole("coder")?.instructions)
        XCTAssertFalse(sheet.isEnabled("instructions"))
        XCTAssertEqual(sheet.actionTitles, ["Customize for Project"])
    }

    func testDeleteProjectRoleAsksFirst() throws {
        try writeProjectRole(mine)
        let sheet = sheet()
        sheet.select("my-role")
        XCTAssertEqual(sheet.actionTitles, ["Delete"])
        var informative: String?
        sheet.confirm = { _, info, _, done in informative = info; done(true) }

        sheet.tap("Delete")

        XCTAssertEqual(informative, "Recipes that use “my-role” will show an error until you pick another role.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: rolesDir.appendingPathComponent("my-role.role.json").path))
        XCTAssertNil(library.role("my-role"))
        XCTAssertFalse(sheet.rows.contains { $0.contains("my-role") })
        XCTAssertNotEqual(sheet.selectedRoleID, "my-role")
    }

    func testUserRoleIsEditedInPlace() throws {
        let dir = userDir.appendingPathComponent("roles")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(mine).write(to: dir.appendingPathComponent("my-role.role.json"))
        library.reload()
        let sheet = sheet()
        XCTAssertTrue(sheet.rows.contains("Mine · my-role · User"))
        sheet.select("my-role")
        sheet.enter("name", "Theirs")
        XCTAssertEqual(try savedRole("my-role", in: dir).name, "Theirs")
        XCTAssertFalse(FileManager.default.fileExists(atPath: rolesDir.path), "no project copy")
    }

    // MARK: New role

    func testNewRoleIDIsValidatedInline() throws {
        let sheet = sheet()
        sheet.tapNewRole()

        sheet.createRole("Bad_Id")
        XCTAssertEqual(sheet.errorText,
                       "Role id “Bad_Id” is invalid; use lowercase letters and digits, with single hyphens between them.")
        XCTAssertTrue(sheet.isEditingNewRole)

        sheet.createRole("coder")
        XCTAssertEqual(sheet.errorText, "Role id “coder” is already used.")
        XCTAssertTrue(sheet.isEditingNewRole)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rolesDir.appendingPathComponent("coder.role.json").path))

        sheet.createRole("fresh-one")
        XCTAssertEqual(sheet.errorText, "")
        XCTAssertEqual(library.roleScope("fresh-one"), .project)
        XCTAssertEqual(sheet.selectedRoleID, "fresh-one")
    }

    // MARK: Agents

    func testOverrideNoteShownWhenProjectSettingsOverride() throws {
        let settings: [String: FlowStageChoice] = [
            "coder": FlowStageChoice(profileID: "codex", model: "gpt-5"),
            "planner": FlowStageChoice(profileID: "claude"),
            "reviewer": FlowStageChoice(profileID: "gone", model: "x"),
        ]
        let sheet = sheet(roleSetting: { settings[$0] })
        sheet.select("coder")
        XCTAssertEqual(sheet.noteText, "This project runs this role with Codex · gpt-5 (Settings ▸ Recipes).")
        sheet.select("planner")
        XCTAssertEqual(sheet.noteText, "This project runs this role with Claude Code (Settings ▸ Recipes).")
        sheet.select("reviewer")
        XCTAssertNil(sheet.noteText, "a profile not installed here overrides nothing")
        sheet.select("designer")
        XCTAssertNil(sheet.noteText)
    }

    // MARK: Commit semantics

    func testInstructionsAreCommittedWhenTheSheetCloses() throws {
        try writeProjectRole(mine)
        let sheet = sheet()
        sheet.select("my-role")
        sheet.typeInstructions(" Twice.")
        XCTAssertEqual(try savedRole("my-role").instructions, "Check.", "not before the pause or the focus leaving")

        sheet.tapDone()

        XCTAssertEqual(try savedRole("my-role").instructions, "Check. Twice.")
    }

    func testSelectingAnotherRoleCommitsTheInstructionsFirst() throws {
        try writeProjectRole(mine)
        let sheet = sheet()
        sheet.select("my-role")
        sheet.typeInstructions(" Twice.")
        sheet.select("coder")
        XCTAssertEqual(try savedRole("my-role").instructions, "Check. Twice.")
        XCTAssertEqual(sheet.text("instructions"), builtInRole("coder")?.instructions)
    }

    // MARK: Entry points

    func testEditRolesItemOpensTheSheetAndLeavesTheNodeRoleUnchanged() throws {
        let url = projectDir.appendingPathComponent("mine.workflow.json")
        try RecipeCoding.encode(WorkflowRecipe(version: 1, name: "mine", description: nil, inputs: [:],
                                               steps: [step("a", role: "coder")])).write(to: url)
        library.reload()
        let panel = WorkflowsPanel(runner: makeRunner(store: WorkflowStore(directory: base.appendingPathComponent("store")),
                                                      host: FakeSessionHost(workspaceRoot: base.appendingPathComponent("ws"))),
                                   library: library, git: FakeGit())
        var opened = 0
        panel.onEditRoles = { opened += 1 }
        panel.select(recipe: "project/mine")
        let editor = try XCTUnwrap(panel.editor)
        editor.outline.selectedNodeID = "a"
        editor.outline.onSelect?("a")
        XCTAssertEqual(editor.inspector.titles("role").last, "Edit roles…")
        let before = editor.inspector.selectedTitle("role")

        editor.inspector.choose("role", "Edit roles…")

        XCTAssertEqual(opened, 1)
        guard case .step(let s)? = editor.recipe.node("a") else { return XCTFail("no step a") }
        XCTAssertEqual(s.role, "coder")
        XCTAssertFalse(editor.hasUnsavedEdits)
        XCTAssertEqual(editor.inspector.selectedTitle("role"), before)

        panel.sidebar.tapRoles()
        XCTAssertEqual(opened, 2, "Roles… under Recipes opens it too")
    }
}

extension RolesSheetTests {
    /// Under a Roast theme the sheet's own buttons and headings follow the shared kit.
    func testRoastButtonsAndHeadings() {
        RoastTestTheme.with(dark: true, roast: true) {
            let s = sheet()
            XCTAssertTrue(s.dialogButtonsForTesting.allSatisfy { $0 is RoastButton })
            XCTAssertTrue(s.headingFontsForTesting.allSatisfy { $0.familyName == "Inter Variable" })
        }
        // Folio II: every theme has the same buttons and heading face.
        RoastTestTheme.with(dark: true, roast: false) {
            let s = sheet()
            XCTAssertTrue(s.dialogButtonsForTesting.allSatisfy { $0 is RoastButton })
            XCTAssertTrue(s.headingFontsForTesting.allSatisfy { $0.familyName == "Inter Variable" })
        }
    }
}

extension RolesSheetTests {
    /// The pop-ups and the model box of the shared inspector form are boxes like its text fields, not bare text or
    /// the system combo box.
    func testFormControlsAreBoxed() throws {
        let form = InspectorForm()
        let popup = form.popup("p") { _ in }
        XCTAssertTrue(popup.boxed)
        XCTAssertEqual(popup.intrinsicContentSize.height, WF.fieldHeight)
        let combo = try XCTUnwrap(form.combo("m") { _ in }.field as? WorkflowComboBox)
        XCTAssertFalse(combo.isBezeled)
        XCTAssertFalse(combo.drawsBackground)
        XCTAssertTrue(combo.cell is PaddedComboCell)
    }
}
