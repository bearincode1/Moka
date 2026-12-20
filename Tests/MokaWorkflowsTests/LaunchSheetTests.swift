import XCTest
import AppKit
import MokaAgents
import MokaCore
import MokaTasks
@testable import MokaWorkflows

@MainActor
final class LaunchSheetTests: XCTestCase {
    private static let profiles = [
        AgentProfile(id: "claude", name: "Claude Code", icon: "sparkles", command: "claude"),
        AgentProfile(id: "codex", name: "Codex", icon: "terminal", command: "codex"),
    ]

    func testSheetStartDisabledUntilValidAndBuildsRequest() async throws {
        let (entry, r) = try investigate()
        let sheet = makeSheet(entry, r, isDirty: { true })
        var started: LaunchRequest?
        sheet.onStart = { started = $0 }

        XCTAssertFalse(sheet.isStartEnabled)
        XCTAssertEqual(sheet.issueTexts, ["✗ Input “brief” is required"])
        XCTAssertEqual(sheet.inputNames, ["brief"])
        XCTAssertEqual(sheet.roleRows, ["researcher · read-only · claude · Agent default"])
        XCTAssertEqual(sheet.baseText, "Starts from abc1234")
        try await waitFor { sheet.warningVisible }
        XCTAssertEqual(sheet.warningText, LaunchSheet.dirtyWarning)

        sheet.tapStart()
        XCTAssertNil(started, "Start does nothing while the plan has errors")

        sheet.setInput("brief", "  Why is indexing slow?\nSee the profile.  ")
        XCTAssertTrue(sheet.isStartEnabled)
        XCTAssertEqual(sheet.issueTexts, [])

        // Overrides the researcher for this run.
        let popup = try XCTUnwrap(sheet.popups["researcher"])
        popup.selectItem(at: 1)
        _ = popup.sendAction(popup.action, to: popup.target)
        XCTAssertEqual(sheet.modelChoices(for: "researcher"), ["gpt-5", "o3"])
        sheet.models["researcher"]?.stringValue = "o3"

        sheet.tapStart()
        let req = try XCTUnwrap(started)
        XCTAssertEqual(req.title, "Why is indexing slow?")
        XCTAssertEqual(req.inputs, ["brief": "Why is indexing slow?\nSee the profile."])
        XCTAssertEqual(req.agents, ["researcher": ResolvedAgent(profileID: "codex", model: "o3", warning: nil)])
        XCTAssertEqual(req.recipe, r)
        XCTAssertEqual(req.recipeText, entry.text)
        XCTAssertEqual(req.scope, .builtIn)
    }

    func testTestCommandLine() throws {
        XCTAssertEqual(LaunchSheet.testCommandLine("swift test"), "Tests run as swift test")
        XCTAssertEqual(LaunchSheet.testCommandLine("  "), "No test command: the validator agent will run the tests.")
        let quick = WorkflowRecipe(version: 1, name: "tested", description: nil, inputs: [:], steps: [
            .step(StepNode(id: "run-tests", role: "validator", prompt: "Run the tests.", command: "{{project.testCommand}}")),
        ])
        XCTAssertTrue(LaunchSheet.usesTestCommand(quick))
        XCTAssertFalse(LaunchSheet.usesTestCommand(try builtInRecipe("investigate")))
        XCTAssertTrue(LaunchSheet.usesTestCommand(try builtInRecipe("quick-fix")))
        // Only a step that runs the project's command counts: a prompt that merely mentions it does not.
        XCTAssertFalse(LaunchSheet.usesTestCommand(try builtInRecipe("goal")), "an agent always runs goal's check")
        XCTAssertFalse(LaunchSheet.usesTestCommand(try builtInRecipe("explore-plan-build")), "its check runs {{checkCommand}}")

        let (entry, r) = try investigate()
        XCTAssertNil(makeSheet(entry, r).testCommandText, "a recipe that does not run the tests says nothing")

        let quickEntry = RecipeEntry(name: "tested", scope: .project, url: nil, text: "", recipe: quick, error: nil)
        var asked = 0
        let unset = makeSheet(quickEntry, quick, onSetTestCommand: { asked += 1 })
        XCTAssertEqual(unset.testCommandText, "No test command: the validator agent will run the tests.")
        XCTAssertTrue(unset.setTestCommandShown)
        unset.tapSetTestCommand()
        XCTAssertEqual(asked, 1)
        let set = makeSheet(quickEntry, quick, testCommand: "swift build && swift test")
        XCTAssertEqual(set.testCommandText, "Tests run as swift build && swift test")
        XCTAssertFalse(set.setTestCommandShown)
    }

    /// The tests line sat next to a spacer with no width of its own, collapsed to a sliver and wrapped one letter per
    /// line: recipes that run the tests opened a sheet taller than the screen.
    func testTestsLineStaysOneShortRow() throws {
        let quick = WorkflowRecipe(version: 1, name: "tested", description: nil, inputs: [:], steps: [
            .step(StepNode(id: "run-tests", role: "validator", prompt: "Run the tests.", command: "{{project.testCommand}}")),
        ])
        let entry = RecipeEntry(name: "tested", scope: .project, url: nil, text: "", recipe: quick, error: nil)
        let plain = RecipeEntry(name: "plain", scope: .project, url: nil, text: "", recipe: WorkflowRecipe(
            version: 1, name: "plain", description: nil, inputs: [:], steps: [
                .step(StepNode(id: "run-tests", role: "validator", prompt: "Run the tests.")),
            ]), error: nil)
        for command in ["", "swift build && swift test"] {
            let with = makeSheet(entry, quick, testCommand: command)
            let without = makeSheet(plain, plain.recipe!, testCommand: command)
            XCTAssertLessThan(with.contentHeight - without.contentHeight, 60, "the tests line adds one row, not a column")
            XCTAssertEqual(with.contentHeight, with.fittingHeight, accuracy: 0.5)
        }
    }

    func testSheetRefitsWhenIssueLinesComeAndGo() throws {
        let (entry, r) = try investigate()
        let sheet = makeSheet(entry, r)
        let withIssue = sheet.contentHeight
        XCTAssertEqual(withIssue, sheet.fittingHeight, accuracy: 0.5)

        sheet.setInput("brief", "Q")
        XCTAssertEqual(sheet.issueTexts, [])
        XCTAssertEqual(sheet.contentHeight, sheet.fittingHeight, accuracy: 0.5,
                       "leftover height must not be spread into the role rows")
        XCTAssertLessThan(sheet.contentHeight, withIssue)

        sheet.setInput("brief", "")
        XCTAssertEqual(sheet.contentHeight, withIssue, accuracy: 0.5)
    }

    func testTitleDefaultsToTheFirstPromptLineCappedAt60() throws {
        let (entry, r) = try investigate()
        let sheet = makeSheet(entry, r)
        sheet.setInput("brief", String(repeating: "a", count: 80) + "\nmore")
        XCTAssertEqual(sheet.request?.title, String(repeating: "a", count: 59) + "…")
        sheet.titleText = "  Indexing  "
        XCTAssertEqual(sheet.request?.title, "Indexing")
    }

    func testProjectWarningsShowAndUntouchedRolesKeepThePlannedAgent() throws {
        let (entry, r) = try investigate()
        let sheet = makeSheet(entry, r, projectSettings: ["researcher": FlowStageChoice(profileID: "gemini", model: "g")])
        XCTAssertEqual(sheet.issueTexts, ["✗ Input “brief” is required",
                                          "▲ researcher: profile `gemini` not installed, using Claude Code"])
        sheet.setInput("brief", "Q")
        XCTAssertEqual(sheet.request?.agents["researcher"],
                       ResolvedAgent(profileID: "claude", model: nil, warning: "researcher: profile `gemini` not installed, using Claude Code"))
    }

    func testOptionalAndDefaultedInputsAreLeftOutWhenBlank() throws {
        var r = recipe(step("a", role: "researcher", prompt: "{{task}} {{mode}} {{spec}}"))
        r.inputs = ["task": WorkflowInput(kind: .prompt, required: true),
                    "mode": WorkflowInput(kind: .string, required: true, defaultValue: "fast"),
                    "spec": WorkflowInput(kind: .file)]
        let text = String(decoding: try RecipeCoding.encode(r), as: UTF8.self)
        let entry = RecipeEntry(name: "test", scope: .project, url: nil, text: text, recipe: r, error: nil)
        let sheet = makeSheet(entry, r)
        XCTAssertEqual(sheet.inputNames, ["mode", "spec", "task"])
        sheet.setInput("task", "Do it")
        XCTAssertTrue(sheet.isStartEnabled)
        XCTAssertEqual(sheet.request?.inputs, ["task": "Do it"])
        sheet.setInput("spec", "/tmp/spec.md")
        XCTAssertEqual(sheet.request?.inputs, ["task": "Do it", "spec": "/tmp/spec.md"])
    }

    /// The quick start: a recipe menu in the heading. Choosing another recipe hands the host what was typed (title,
    /// task text, the task it came from) so the other recipe's sheet starts from it.
    func testRecipeMenuSwitchesAndCarriesWhatWasTyped() throws {
        let (inv, r) = try investigate()
        let qfText = try XCTUnwrap(try BuiltInResources.recipes().first { $0.name == "quick-fix" }).text
        let qf = RecipeEntry(name: "quick-fix", scope: .builtIn, url: nil, text: qfText, recipe: try builtInRecipe("quick-fix"), error: nil)
        let broken = RecipeEntry(name: "broken", scope: .project, url: nil, text: "{", recipe: nil, error: "bad")
        let sheet = makeSheet(qf, try builtInRecipe("quick-fix"), recipes: [qf, inv, broken])
        XCTAssertEqual(sheet.recipeTitles, ["quick-fix", "investigate"], "recipes that cannot run are left out")
        XCTAssertEqual(sheet.selectedRecipeID, "builtIn/quick-fix")
        let origin = TaskOrigin(source: .jira, key: "P-7", title: "Cart")
        sheet.apply(LaunchCarry(title: "Cart", task: "Fix the cart", taskOrigin: origin))
        XCTAssertEqual(sheet.inputValue("task"), "Fix the cart")

        var switched: (RecipeEntry, LaunchCarry)?
        sheet.onSwitchRecipe = { switched = ($0, $1) }
        sheet.chooseRecipeForTesting("builtIn/investigate")
        XCTAssertEqual(switched?.0.id, "builtIn/investigate")
        XCTAssertEqual(switched?.1, LaunchCarry(title: "Cart", task: "Fix the cart", taskOrigin: origin))

        let next = makeSheet(inv, r, recipes: [qf, inv])
        next.apply(try XCTUnwrap(switched?.1))
        XCTAssertEqual(next.inputValue("brief"), "Fix the cart", "the task text goes in the other recipe's prompt")
        XCTAssertEqual(next.titleText, "Cart")
        XCTAssertEqual(next.taskOrigin, origin)
        XCTAssertEqual(next.selectedRecipeID, "builtIn/investigate")

        // One recipe: no menu.
        XCTAssertTrue(makeSheet(inv, r).recipeTitles.isEmpty)
    }

    // MARK: Helpers

    /// A recipe taller than the window: the sheet keeps within the window (it would otherwise run off the screen and
    /// resize the window behind it), the form scrolls, and Start stays in view.
    func testSheetStaysWithinASmallWindowAndKeepsStartInView() throws {
        let (entry, r) = try investigate()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 420), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        let before = window.frame
        let sheet = makeSheet(entry, r)
        XCTAssertGreaterThan(sheet.fittingHeight, 420, "the form is taller than this window")
        sheet.present(in: window)
        defer { window.endSheet(window.attachedSheet ?? window) }
        XCTAssertLessThanOrEqual(sheet.contentHeight, 420 - 20)
        XCTAssertTrue(sheet.startIsVisible, "Start sits under the scrolling form")
        XCTAssertEqual(window.frame, before, "the window behind keeps its size")
    }

    func testShowsRecipeMap() throws {
        let (entry, r) = try investigate()
        let sheet = makeSheet(entry, r)
        XCTAssertEqual(sheet.mapNodeIDs, r.allNodes.map(\.id))
        XCTAssertGreaterThan(sheet.mapHeight, 40)
        XCTAssertLessThanOrEqual(sheet.mapHeight, 220)
        XCTAssertEqual(sheet.contentHeight, sheet.fittingHeight, accuracy: 0.5, "the sheet fits its content, map included")
    }

    func testLongRecipeMapIsCapped() throws {
        let long = WorkflowRecipe(version: 1, name: "long", description: nil, inputs: [:],
                                  steps: (1...40).map { step("s\($0)", role: "researcher") })
        let entry = RecipeEntry(name: "long", scope: .project, url: nil, text: "", recipe: long, error: nil)
        let sheet = makeSheet(entry, long)
        XCTAssertEqual(sheet.mapNodeIDs.count, 40)
        XCTAssertEqual(sheet.mapHeight, 220, accuracy: 0.5)
    }

    func testNoMapForUnparsedRecipe() throws {
        let (_, r) = try investigate()
        let entry = RecipeEntry(name: "broken", scope: .project, url: nil, text: "{", recipe: nil, error: "bad")
        XCTAssertEqual(makeSheet(entry, r).mapNodeIDs, [])
    }

    func testReviewFixesChoice() throws {
        let gated = try builtInRecipe("openspec-change")
        let entry = RecipeEntry(name: "openspec-change", scope: .builtIn, url: nil, text: "", recipe: gated, error: nil)
        let sheet = makeSheet(entry, gated)
        XCTAssertEqual(sheet.fixModeTitles, ["Manual", "Prepare fixes", "Full auto"])
        for name in sheet.inputNames { sheet.setInput(name, "x") }
        XCTAssertEqual(sheet.request?.fixMode, .prepare)
        sheet.chooseFixModeForTesting(.auto)
        XCTAssertEqual(sheet.request?.fixMode, .auto)
    }

    func testLaunchToggle() throws {
        let (inv, invRecipe) = try investigate()
        XCTAssertFalse(makeSheet(inv, invRecipe).specReviewVisible, "no approval gate, no choice")

        var gated = try builtInRecipe("openspec-change")
        let entry = RecipeEntry(name: "openspec-change", scope: .builtIn, url: nil, text: "", recipe: gated, error: nil)
        let sheet = makeSheet(entry, gated)
        XCTAssertTrue(sheet.specReviewVisible)
        XCTAssertEqual(sheet.specReviewTitle, "Review the spec in a draft PR")
        XCTAssertFalse(sheet.specReviewOn, "a gate with no reviewIn reviews locally")
        for name in sheet.inputNames { sheet.setInput(name, "x") }
        XCTAssertEqual(sheet.request?.specReviewInPR, false)
        sheet.specReviewOn = true
        XCTAssertEqual(sheet.request?.specReviewInPR, true)

        gated.steps = gated.steps.map { node in
            guard case .approval(var a) = node else { return node }
            a.reviewIn = .draftPR
            return .approval(a)
        }
        let byRecipe = makeSheet(RecipeEntry(name: "openspec-change", scope: .project, url: nil, text: "", recipe: gated, error: nil),
                                 gated)
        XCTAssertTrue(byRecipe.specReviewOn, "the recipe's reviewIn sets the default")
    }

    private func investigate() throws -> (RecipeEntry, WorkflowRecipe) {
        let text = try XCTUnwrap(try BuiltInResources.recipes().first { $0.name == "investigate" }).text
        let r = try builtInRecipe("investigate")
        return (RecipeEntry(name: "investigate", scope: .builtIn, url: nil, text: text, recipe: r, error: nil), r)
    }

    private func makeSheet(_ entry: RecipeEntry, _ r: WorkflowRecipe, projectSettings: [String: FlowStageChoice] = [:],
                           recipes: [RecipeEntry] = [], isDirty: @escaping () async -> Bool = { false },
                           testCommand: String = "", onSetTestCommand: (() -> Void)? = nil) -> LaunchSheet {
        LaunchSheet(entry: entry, recipes: recipes, planner: { inputs, choices in
            LaunchPlanner.plan(recipe: r, inputs: inputs, role: builtInRole,
                               projectSettings: projectSettings.merging(choices) { $1 }, defaultProfile: "claude",
                               profileExists: { ["claude", "codex"].contains($0) },
                               profileName: { id in Self.profiles.first { $0.id == id }?.name ?? id })
        }, role: builtInRole, profiles: Self.profiles,
           advertisedModels: { $0 == "codex" ? ["gpt-5", "o3"] : [] }, isDirty: isDirty, baseCommit: "abc1234def567",
           testCommand: testCommand, onSetTestCommand: onSetTestCommand)
    }

    private func waitFor(_ cond: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(2)
        while !cond() {
            if Date() > deadline { return XCTFail("timed out") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    // MARK: Reviewer hint

    private func reviewSheet(suggest: Bool, verified: Set<String>, models: @escaping (String) -> [String] = { _ in [] })
        -> LaunchSheet {
        let r = recipe(step("code", role: "coder"), .review(ReviewNode(id: "rev", role: "reviewer")))
        let entry = RecipeEntry(name: "cr", scope: .project, url: nil, text: "", recipe: r, error: nil)
        let same = FlowStageChoice(profileID: "claude", model: "opus")
        return LaunchSheet(entry: entry, planner: { inputs, choices in
            LaunchPlanner.plan(recipe: r, inputs: inputs, role: builtInRole,
                               projectSettings: ["coder": same, "reviewer": same].merging(choices) { $1 }, defaultProfile: "claude",
                               profileExists: { ["claude", "codex"].contains($0) },
                               profileName: { id in Self.profiles.first { $0.id == id }?.name ?? id })
        }, role: builtInRole, profiles: Self.profiles, advertisedModels: models, isDirty: { false }, baseCommit: "abc1234",
           suggestReviewers: suggest, verifiedProfiles: verified)
    }

    func testHintShowsForReviewerSharingCodersModelAndUseSwitchesIt() throws {
        let sheet = reviewSheet(suggest: true, verified: ["claude", "codex"])
        XCTAssertEqual(sheet.hintText(for: "reviewer"), "Same agent and model as coder. A different model often catches more.")
        XCTAssertEqual(sheet.suggestionTitle(for: "reviewer"), "Use Codex")
        XCTAssertNil(sheet.hintText(for: "coder"), "writers get no hint")
        sheet.tapUseSuggestion(for: "reviewer")
        XCTAssertEqual(sheet.roleChoices["reviewer"]?.profileID, "codex")
        XCTAssertNil(sheet.roleChoices["reviewer"]?.model)
        XCTAssertNil(sheet.hintText(for: "reviewer"))
    }

    func testSuggestionOfAnotherModelOfTheSameAgent() throws {
        let sheet = reviewSheet(suggest: true, verified: ["claude"], models: { $0 == "claude" ? ["opus", "sonnet"] : [] })
        XCTAssertEqual(sheet.suggestionTitle(for: "reviewer"), "Use sonnet")
        sheet.tapUseSuggestion(for: "reviewer")
        XCTAssertEqual(sheet.roleChoices["reviewer"], FlowStageChoice(profileID: "claude", model: "sonnet"))
        XCTAssertNil(sheet.hintText(for: "reviewer"))
    }

    func testHintGoesWhenTheUserChangesTheModel() throws {
        let sheet = reviewSheet(suggest: true, verified: [])
        XCTAssertNotNil(sheet.hintText(for: "reviewer"))
        sheet.models["reviewer"]?.stringValue = "haiku"
        sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: sheet.models["reviewer"]))
        XCTAssertNil(sheet.hintText(for: "reviewer"))
    }

    func testNoHintWhenSettingIsOff() throws {
        XCTAssertNil(reviewSheet(suggest: false, verified: ["codex"]).hintText(for: "reviewer"))
    }

    func testHintWithoutButtonWhenNothingToSuggest() throws {
        let sheet = reviewSheet(suggest: true, verified: [])
        XCTAssertNotNil(sheet.hintText(for: "reviewer"))
        XCTAssertNil(sheet.suggestionTitle(for: "reviewer"))
    }
}

/// The run sheet is built from the shared form kit, like every other sheet.
extension LaunchSheetTests {
    private func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { ($0 as? T).map { [$0] } ?? [] + all(type, in: $0) }
    }

    /// The line fragments the text view's text is laid out in.
    private func lineCount(_ textView: NSTextView) -> Int {
        guard let manager = textView.layoutManager else { return 0 }
        var count = 0, index = 0
        while index < manager.numberOfGlyphs {
            var range = NSRange()
            manager.lineFragmentRect(forGlyphAt: index, effectiveRange: &range)
            count += 1
            index = NSMaxRange(range)
        }
        return count
    }

    /// The Task prompt is as wide as its scroll viewport and wraps there: long lines are read by scrolling down, and
    /// what is submitted is what was typed.
    func testTaskPromptWrapsAtTheViewportWidth() throws {
        let (entry, r) = try investigate()
        let sheet = makeSheet(entry, r)
        let root = sheet.rootForTesting
        root.layoutSubtreeIfNeeded()
        let area = try XCTUnwrap(all(FieldTextArea.self, in: root).first)
        let scroll = try XCTUnwrap(area.textView.enclosingScrollView)
        let viewport = scroll.contentView.bounds.width
        XCTAssertGreaterThan(viewport, 300, "the prompt fills the sheet's width")

        let long = String(repeating: "wrap this long line ", count: 40).trimmingCharacters(in: .whitespaces)
        sheet.setInput("brief", long)
        root.layoutSubtreeIfNeeded()

        XCTAssertEqual(area.textView.frame.width, viewport, accuracy: 0.5, "the text view is the viewport's width")
        XCTAssertLessThanOrEqual(scroll.contentView.documentRect.width, viewport + 0.5, "nothing to scroll sideways")
        XCTAssertFalse(scroll.hasHorizontalScroller, "the box scrolls vertically only")
        let container = try XCTUnwrap(area.textView.textContainer)
        area.textView.layoutManager?.ensureLayout(for: container)
        XCTAssertGreaterThan(lineCount(area.textView), 1, "the long line wraps")
        XCTAssertEqual(sheet.request?.inputs["brief"], long, "the text is submitted as it was typed")
    }

    func testSheetUsesTheSharedKit() throws {
        let (entry, r) = try investigate()
        RoastTestTheme.with(dark: true, roast: true) {
            let sheet = makeSheet(entry, r, isDirty: { false })
            let root = sheet.rootForTesting
            XCTAssertTrue(all(NSComboBox.self, in: root).isEmpty)
            XCTAssertTrue(all(FlatPopUpButton.self, in: root).isEmpty)
            XCTAssertFalse(all(FieldPopUpButton.self, in: root).isEmpty)
            XCTAssertFalse(all(FieldSuggestBox.self, in: root).isEmpty)
            XCTAssertFalse(all(FieldTextArea.self, in: root).isEmpty)
            XCTAssertEqual(sheet.headingFontForTesting.familyName, "Inter Variable")
            let buttons = sheet.visibleButtonsForTesting
            XCTAssertTrue(buttons.allSatisfy { $0 is RoastButton })
            XCTAssertEqual(buttons.map(\.keyEquivalent), ["\u{1b}", "\r"])
        }
        RoastTestTheme.with(dark: true, roast: false) {
            let sheet = makeSheet(entry, r, isDirty: { false })
            // Folio II: every theme has the same buttons and heading face.
            XCTAssertTrue(sheet.visibleButtonsForTesting.allSatisfy { $0 is RoastButton })
            XCTAssertEqual(sheet.headingFontForTesting.familyName, "Inter Variable")
        }
    }
}
