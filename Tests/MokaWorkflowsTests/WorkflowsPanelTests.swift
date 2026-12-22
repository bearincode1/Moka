import XCTest
import AppKit
import MokaTasks
@testable import MokaWorkflows

@MainActor
final class WorkflowsPanelTests: XCTestCase {
    private var projectRoot: URL!

    override func setUp() async throws {
        projectRoot = FileManager.default.temporaryDirectory.appendingPathComponent("wfpanel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: projectRoot)
    }

    private func library() -> WorkflowLibrary {
        WorkflowLibrary(projectRoot: projectRoot.path, userDirectory: projectRoot.appendingPathComponent("user"))
    }

    /// A finished run created `minutesAgo` before the fake clock's now.
    private func run(_ title: String, recipeName: String = "test", minutesAgo: Double) -> WorkflowRun {
        var r = recipe(step("a"))
        r.name = recipeName
        let t = Date(timeIntervalSince1970: 1_700_000_000 - minutesAgo * 60)
        return WorkflowRun(title: title, slug: StepText.slug(title), recipe: r, recipeText: "", recipeScope: .project,
                           inputs: [:], agents: [:], baseCommit: "base", createdAt: t, updatedAt: t, status: .completed)
    }

    /// A runner over a store holding `runs`.
    private func runner(_ runs: [WorkflowRun]) throws -> WorkflowRunner {
        let store = WorkflowStore(directory: projectRoot.appendingPathComponent("store"))
        for r in runs { try store.save(r) }
        return makeRunner(store: store, host: FakeSessionHost(workspaceRoot: projectRoot.appendingPathComponent("ws")))
    }

    private func frame(_ view: NSView, in panel: NSView) -> NSRect { panel.convert(view.bounds, from: view) }

    private var projectRecipes: URL { projectRoot.appendingPathComponent(".moka/workflows") }
    private var userRecipes: URL { projectRoot.appendingPathComponent("user") }

    /// Writes the recipe `name` to `dir` and returns its file.
    @discardableResult
    private func write(recipeNamed name: String, steps: [WorkflowNode] = [], to dir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(name).workflow.json")
        try RecipeCoding.encode(WorkflowRecipe(version: 1, name: name, description: nil, inputs: [:], steps: steps))
            .write(to: url)
        return url
    }

    /// Chooses a menu item as the user does.
    private func choose(_ item: NSMenuItem) { _ = item.target?.perform(item.action, with: item) }

    /// The context menu of a right-click on the recipe's row.
    private func menu(for id: String, in panel: WorkflowsPanel) throws -> NSMenu {
        let row = panel.sidebar.recipeRow(id)
        XCTAssertGreaterThanOrEqual(row, 0, "\(id) is listed")
        return panel.sidebar.recipeMenu(forRow: row)
    }

    func testSidebarSharesWindowBackdropAndCanBeHiddenWithoutClearingRun() throws {
        let completed = run("Cart", minutesAgo: 1)
        let panel = WorkflowsPanel(runner: try runner([completed]), library: library(), git: FakeGit())
        panel.layoutSubtreeIfNeeded()
        let runView = try XCTUnwrap(panel.runView)
        let originalWidth = runView.frame.width
        XCTAssertFalse(panel.sidebar.usesWindowBackdrop, "Folio II: the sidebar is its own island")

        panel.isSidebarHidden = true
        panel.layoutSubtreeIfNeeded()
        XCTAssertTrue(panel.sidebar.isHidden)
        XCTAssertGreaterThan(runView.frame.width, originalWidth)
        XCTAssertEqual(panel.selectedRunID, completed.id)

        panel.isSidebarHidden = false
        panel.layoutSubtreeIfNeeded()
        XCTAssertFalse(panel.sidebar.isHidden)
        XCTAssertTrue(panel.runView === runView)
        XCTAssertEqual(runView.frame.width, originalWidth, accuracy: 1)
    }

    func testDraggedSidebarWidthHoldsAcrossRelayoutAndReselection() throws {
        let a = run("Cart", minutesAgo: 1), b = run("Login", minutesAgo: 2)
        let defaults = try scratchDefaults()
        let panel = WorkflowsPanel(runner: try runner([a, b]), library: library(), git: FakeGit(), defaults: defaults)
        panel.layoutSubtreeIfNeeded()

        panel.split.dragForTesting(by: 400 - WorkflowsPanel.initialSidebarWidth)
        panel.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.sidebar.frame.width, 400, accuracy: 1, "the drag moves the divider")

        panel.select(run: b.id)
        panel.layoutSubtreeIfNeeded()
        panel.select(run: a.id)
        panel.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.sidebar.frame.width, 400, accuracy: 1, "a new detail does not reset the width")

        let next = WorkflowsPanel(runner: try runner([a, b]), library: library(), git: FakeGit(), defaults: defaults)
        next.layoutSubtreeIfNeeded()
        XCTAssertEqual(next.sidebar.frame.width, 400, accuracy: 1, "nor does the next launch")
    }

    func testTheLineBetweenRunsAndRecipesMovesAndStays() throws {
        let defaults = try scratchDefaults()
        func make() throws -> WorkflowsPanel {
            let panel = WorkflowsPanel(runner: try runner([run("Cart", minutesAgo: 1)]), library: library(), git: FakeGit(), defaults: defaults)
            panel.frame = NSRect(x: 0, y: 0, width: 1000, height: 800)
            panel.layoutSubtreeIfNeeded()
            return panel
        }
        let sidebar = try make().sidebar
        XCTAssertEqual(sidebar.runsSection.frame.height, 400, accuracy: 1)
        sidebar.split.dragForTesting(by: 150)
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(sidebar.runsSection.frame.height, 550, accuracy: 1)
        XCTAssertEqual(sidebar.recipesSection.frame.height, 250, accuracy: 1)
        XCTAssertEqual(try make().sidebar.runsSection.frame.height, 550, accuracy: 1)
    }

    private func scratchDefaults() throws -> UserDefaults {
        let suite = "WorkflowsPanelTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    /// Expanding a run's nested steps keeps the list inside the sidebar instead of widening it by their indentation,
    /// under the panel beside it.
    func testExpandedNestedStepsStayInsideTheSidebar() throws {
        let body: [WorkflowNode] = [step("apply"), step("run-tests"), step("review", role: "reviewer")]
        var r = run("Invoice exemptions for test accounts", minutesAgo: 1)
        r.recipe = recipe(step("explore"), .loop(RepeatNode(id: "apply-loop", steps: body, maxIterations: 3,
                                                             stopCondition: .verdict(.approved, of: "review"), onMaxIterations: .pause)))
        r.status = .running
        let panel = WorkflowsPanel(runner: try runner([r]), library: library(), git: FakeGit())
        panel.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        panel.layoutSubtreeIfNeeded()
        panel.sidebar.expandRunFully(r.id)
        panel.layoutSubtreeIfNeeded()
        let w = panel.sidebar.runsListWidths
        XCTAssertEqual(w.list, w.visible, accuracy: 0.5)
    }

    func testSidebarRowsShowTaskKeyAndTooltipListsProvenance() throws {
        var jira = run("Login fix", minutesAgo: 5)
        jira.taskOrigin = TaskOrigin(source: .jira, key: "ABC-12", url: nil, title: "Fix login")
        jira.branch = "moka/fix-login"
        let standalone = run("Cart", minutesAgo: 1)
        let runner = try runner([jira, standalone])
        let panel = WorkflowsPanel(runner: runner, library: library(), git: FakeGit())
        panel.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        panel.layoutSubtreeIfNeeded()

        XCTAssertEqual(panel.sidebar.runRowTexts, ["↑ Cart", "↑ Login fix  ABC-12"], "the key is secondary text after the title")
        XCTAssertEqual(panel.sidebar.runRowTooltip(jira.id),
                       "Ready to finish · <1 min\nTask: Jira ABC-12 · Fix login\nBranch: moka/fix-login\nBase commit: base")
        XCTAssertEqual(panel.sidebar.runRowTooltip(standalone.id), "Ready to finish · <1 min\nBase commit: base",
                       "no task line for a standalone run")
    }

    func testSidebarListsRunsAboveRecipesWithNeedsYouFirst() async throws {
        let oldest = run("Flaky cart test", minutesAgo: 60)
        let middle = run("a11y fixes", minutesAgo: 30)
        let newest = run("Coupon codes", minutesAgo: 1)
        let runner = try runner([middle, newest, oldest])
        runner.update(oldest.id) { $0.status = .needsUser(.approval) }
        let panel = WorkflowsPanel(runner: runner, library: library(), git: FakeGit())
        panel.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        panel.layoutSubtreeIfNeeded()

        XCTAssertEqual(panel.sidebar.listedRunIDs, [oldest.id, newest.id, middle.id],
                       "runs needing the user first, then newest first")
        XCTAssertEqual(panel.sidebar.runRowTexts.first, "▲ Flaky cart test")
        let runs = frame(panel.sidebar.runsSection, in: panel)
        let recipes = frame(panel.sidebar.recipesSection, in: panel)
        XCTAssertGreaterThan(runs.height, 0)
        XCTAssertGreaterThan(recipes.height, 0)
        XCTAssertGreaterThanOrEqual(runs.minY, recipes.maxY, "Runs sit above Recipes")
        XCTAssertTrue(panel.sidebar.recipeGroups.contains { $0.group == "Built-in" && $0.names.contains("investigate") })

        // A run that changes moves to its group; selecting a run follows it.
        panel.select(run: middle.id)
        XCTAssertEqual(panel.selectedRunID, middle.id)
        runner.update(middle.id) { $0.status = .needsUser(.questions) }
        XCTAssertEqual(panel.sidebar.listedRunIDs, [middle.id, oldest.id, newest.id])
        XCTAssertEqual(panel.selectedRunID, middle.id)
        XCTAssertEqual(panel.sidebar.selectedRunRow, 0)

        // The selected run's view, kept across updates, with the panel's callbacks.
        let runView = try XCTUnwrap(panel.runView)
        XCTAssertEqual(runView.runID, middle.id)
        XCTAssertEqual(panel.contentTitle, "")
        runner.update(middle.id) { $0.status = .completed }
        XCTAssertTrue(panel.runView === runView)
        var finished: [UUID] = []
        panel.onFinish = { finished.append($0) }
        runner.update(middle.id) { $0.anchorSession = middle.id }
        runView.tapHeaderButton("Finish…")
        for _ in 0..<50 where finished.isEmpty { await settle() } // once the worktree is writable again
        XCTAssertEqual(finished, [middle.id])

        // Selecting a recipe leaves the runs.
        panel.select(recipe: "builtIn/investigate")
        XCTAssertNil(panel.selectedRunID)
        XCTAssertEqual(panel.contentTitle, "investigate")
        XCTAssertEqual(panel.contentRows, ["• Investigate  researcher"], "the recipe tree, read-only")
        XCTAssertNil(panel.runView)

        // Each run expands to its node tree with the state of each execution; a repeat shows its latest pass.
        let loop = WorkflowNode.loop(RepeatNode(id: "code-loop", steps: [step("implement"), step("review")], maxIterations: 3))
        runner.update(newest.id) { r in
            r.recipe = recipe(step("plan"), loop)
            r.executions = [
                "plan": NodeExecution(key: "plan", nodeID: "plan", state: .done),
                "code-loop": NodeExecution(key: "code-loop", nodeID: "code-loop", state: .running, pass: 2),
                "code-loop[1]/implement": NodeExecution(key: "code-loop[1]/implement", nodeID: "implement", state: .done),
                "code-loop[1]/review": NodeExecution(key: "code-loop[1]/review", nodeID: "review", state: .done),
                "code-loop[2]/implement": NodeExecution(key: "code-loop[2]/implement", nodeID: "implement",
                                                        state: .running),
            ]
        }
        XCTAssertEqual(panel.sidebar.nodeRowTexts(newest.id),
                       ["✓ plan", "◐ code-loop  pass 2 of 3", "  ◐ implement", "  ○ review"])
    }

    func testInvalidRecipeRowShowsError() throws {
        let dir = projectRoot.appendingPathComponent(".moka/workflows")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "{ not json".write(to: dir.appendingPathComponent("broken.workflow.json"), atomically: true, encoding: .utf8)
        let lib = library()
        let error = try XCTUnwrap(lib.recipes.first { $0.name == "broken" }?.error)
        let panel = WorkflowsPanel(runner: try runner([]), library: lib, git: FakeGit())
        var launched: [String] = []
        panel.onLaunch = { launched.append($0.id) }

        XCTAssertTrue(panel.sidebar.recipeGroups.contains { $0.group == "Project" && $0.names == ["broken"] })
        let broken = try XCTUnwrap(panel.sidebar.recipeCell(for: "project/broken"))
        XCTAssertFalse(broken.errorMark.isHidden)
        XCTAssertEqual(broken.errorMark.stringValue, "✗")
        XCTAssertEqual(broken.toolTip, error)
        XCTAssertTrue(broken.launchButton.isHidden, "an invalid recipe cannot be launched")

        let valid = try XCTUnwrap(panel.sidebar.recipeCell(for: "builtIn/investigate"))
        XCTAssertTrue(valid.errorMark.isHidden)
        XCTAssertFalse(valid.launchButton.isHidden)
        valid.launchButton.performClick(nil)
        XCTAssertEqual(launched, ["builtIn/investigate"])

        panel.select(recipe: "project/broken")
        XCTAssertEqual(panel.contentTitle, "broken")
        XCTAssertEqual(panel.contentSubtitle, error)

        // `+` creates project recipes: blank, or a copy of a built-in.
        let menu = panel.sidebar.newRecipeMenu()
        XCTAssertEqual(menu.items.map(\.title), ["Blank Recipe", "From Built-in"])
        XCTAssertEqual(menu.items[1].submenu?.items.map(\.title), [
            "bugfix", "explore-plan-build", "feature-pipeline", "goal", "investigate", "openspec-change", "openspec-cli", "quick-fix", "tdd",
        ])
        panel.sidebar.onNewBlank?()
        panel.sidebar.onNewBlank?()
        let investigate = try XCTUnwrap(lib.recipes.first { $0.id == "builtIn/investigate" })
        panel.sidebar.onNewFromBuiltIn?(investigate)
        XCTAssertEqual(panel.sidebar.recipeGroups.first?.names, ["broken", "investigate", "new-recipe", "new-recipe-2"])
        XCTAssertEqual(panel.contentTitle, "investigate", "the new recipe is selected")
        XCTAssertNotNil(lib.recipes.first { $0.id == "project/investigate" }?.recipe)
    }

    func testDeletingARecipeAsksFirstAndRemovesOnlyTheClickedScopesFile() throws {
        let project = try write(recipeNamed: "mine", to: projectRecipes)
        let user = try write(recipeNamed: "mine", to: userRecipes) // shadowed by the project one
        try "{ not json".write(to: projectRecipes.appendingPathComponent("broken.workflow.json"), atomically: true,
                               encoding: .utf8)
        let lib = library()
        let panel = WorkflowsPanel(runner: try runner([]), library: lib, git: FakeGit())
        panel.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        panel.layoutSubtreeIfNeeded()
        var asked: [String] = []
        var answer = false
        panel.confirm = { message, informative, button, done in
            asked.append("\(message) | \(informative) | \(button)")
            done(answer)
        }
        panel.report = { title, message in XCTFail("no error expected: \(title): \(message)") }

        // Every project and user recipe can be deleted, shadowed and invalid ones included; built-in ones cannot.
        for id in ["project/mine", "user/mine", "project/broken"] {
            XCTAssertEqual(try menu(for: id, in: panel).items.map(\.title), ["Delete Recipe…"], id)
        }
        XCTAssertEqual(try menu(for: "builtIn/investigate", in: panel).items.map(\.title), [])

        // The menu belongs to the row that was clicked, not to the selection.
        panel.select(recipe: "project/mine")
        let clicked = try menu(for: "user/mine", in: panel)
        choose(clicked.items[0])
        XCTAssertEqual(asked, ["Delete recipe “mine”? | The user copy of this recipe is deleted from disk. "
                               + "This cannot be undone. | Delete"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: user.path), "cancelled: nothing is deleted")
        XCTAssertTrue(panel.sidebar.recipeGroups.contains { $0.group == "User" && $0.names == ["mine"] })

        answer = true
        choose(clicked.items[0])
        XCTAssertFalse(FileManager.default.fileExists(atPath: user.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: project.path), "the project copy stays")
        XCTAssertTrue(panel.sidebar.recipeGroups.contains { $0.group == "Project" && $0.names == ["broken", "mine"] })
        XCTAssertFalse(panel.sidebar.recipeGroups.contains { $0.group == "User" })
        XCTAssertEqual(panel.contentTitle, "mine", "the selected recipe is still there")
    }

    func testDeletingTheSelectedRecipeDropsItsEditsNotSavedYet() throws {
        let url = try write(recipeNamed: "mine", steps: [step("a")], to: projectRecipes)
        let lib = library()
        let panel = WorkflowsPanel(runner: try runner([]), library: lib, git: FakeGit())
        panel.select(recipe: "project/mine")
        let editor = try XCTUnwrap(panel.editor)
        editor.tap("+ Step")
        XCTAssertTrue(editor.hasUnsavedEdits, "an edit waiting for its save")
        panel.confirm = { _, _, _, done in done(true) }
        panel.report = { title, message in XCTFail("no error expected: \(title): \(message)") }

        choose(try menu(for: "project/mine", in: panel).items[0])

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        RunLoop.main.run(until: Date().addingTimeInterval(0.5)) // the debounced save goes by
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "the file stays deleted: the pending save found it gone")
        XCTAssertNil(panel.editor)
        XCTAssertEqual(panel.contentTitle, "")
        XCTAssertFalse(panel.sidebar.recipeGroups.contains { $0.names.contains("mine") })
    }

    func testARecipeThatCannotBeDeletedShowsWhyAndStaysListed() throws {
        let url = try write(recipeNamed: "mine", to: projectRecipes)
        let lib = library()
        let panel = WorkflowsPanel(runner: try runner([]), library: lib, git: FakeGit())
        try FileManager.default.removeItem(at: url) // gone behind the library's back
        var failures: [String] = []
        panel.confirm = { _, _, _, done in done(true) }
        panel.report = { failures.append("\($0): \($1)") }

        choose(try menu(for: "project/mine", in: panel).items[0])

        XCTAssertEqual(failures.count, 1)
        XCTAssertTrue(failures[0].hasPrefix("Could not delete the recipe: "), failures[0])
        XCTAssertTrue(panel.sidebar.recipeGroups.contains { $0.group == "Project" && $0.names == ["mine"] },
                      "the recipe is still listed")
    }

    func testSearchFiltersRuns() throws {
        let cart = run("Fix the cart", minutesAgo: 3)
        let login = run("Login form", recipeName: "feature-pipeline", minutesAgo: 2)
        let other = run("Docs", minutesAgo: 1)
        let panel = WorkflowsPanel(runner: try runner([cart, login, other]), library: library(), git: FakeGit())
        XCTAssertEqual(panel.sidebar.listedRunIDs, [other.id, login.id, cart.id])

        panel.sidebar.search("CART")
        XCTAssertEqual(panel.sidebar.listedRunIDs, [cart.id], "matches the title, ignoring case")
        panel.sidebar.search("pipeline")
        XCTAssertEqual(panel.sidebar.listedRunIDs, [login.id], "matches the recipe name")
        panel.sidebar.search("nothing like it")
        XCTAssertEqual(panel.sidebar.listedRunIDs, [])
        panel.sidebar.search("")
        XCTAssertEqual(panel.sidebar.listedRunIDs, [other.id, login.id, cart.id])

        // A selected run filtered out is selected again when it comes back.
        panel.select(run: cart.id)
        panel.sidebar.search("Docs")
        XCTAssertEqual(panel.sidebar.selectedRunRow, -1)
        panel.sidebar.search("")
        XCTAssertEqual(panel.sidebar.selectedRunRow, 2)
        XCTAssertEqual(panel.selectedRunID, cart.id)
    }

    func testRunUpdatesKeepTheOutlineItemsAndScrollPosition() throws {
        let runs = (0..<30).map { run("Run \($0)", minutesAgo: Double($0)) }
        let runner = try runner(runs)
        let panel = WorkflowsPanel(runner: runner, library: library(), git: FakeGit())
        panel.frame = NSRect(x: 0, y: 0, width: 900, height: 400)
        panel.layoutSubtreeIfNeeded()
        let selected = runs[0]
        panel.select(run: selected.id)
        XCTAssertEqual(panel.sidebar.selectedRunRow, 0)
        panel.sidebar.scrollRunsToBottom()
        panel.layoutSubtreeIfNeeded()
        let origin = panel.sidebar.runsScrollOrigin
        XCTAssertGreaterThan(origin.y, 0, "the runs list is scrolled down")
        let item = try XCTUnwrap(panel.sidebar.outlineItem(forRun: selected.id))

        // A step of another run moves on: only that run changes.
        runner.update(runs[20].id) { $0.executions["a"] = NodeExecution(key: "a", nodeID: "a", state: .done) }
        panel.layoutSubtreeIfNeeded()
        XCTAssertTrue(panel.sidebar.outlineItem(forRun: selected.id) === item)
        XCTAssertEqual(panel.sidebar.runsScrollOrigin, origin, "the selected run is not scrolled back into view")
        XCTAssertEqual(panel.sidebar.selectedRunRow, 0)
        XCTAssertEqual(panel.sidebar.nodeRowTexts(runs[20].id), ["✓ a"])

        // A run that needs the user moves to the top: the list is reloaded but stays where it was.
        runner.update(runs[25].id) { $0.status = .needsUser(.approval) }
        panel.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.sidebar.listedRunIDs.first, runs[25].id)
        XCTAssertTrue(panel.sidebar.outlineItem(forRun: selected.id) === item)
        XCTAssertEqual(panel.sidebar.runsScrollOrigin, origin)
        XCTAssertEqual(panel.sidebar.selectedRunRow, 2, "the selection follows its run (below the expanded waiting run)")
        XCTAssertEqual(panel.selectedRunID, selected.id)
    }

    func testCollapsedNodeStaysCollapsedAfterAnUpdate() throws {
        let active = run("Active", minutesAgo: 1)
        let runner = try runner([active])
        let loop = WorkflowNode.loop(RepeatNode(id: "code-loop", steps: [step("implement")], maxIterations: 3))
        runner.update(active.id) { r in
            r.recipe = recipe(step("plan"), loop)
            r.status = .running
            r.executions = ["plan": NodeExecution(key: "plan", nodeID: "plan", state: .running)]
        }
        let panel = WorkflowsPanel(runner: runner, library: library(), git: FakeGit())
        XCTAssertTrue(panel.sidebar.isNodeExpanded(run: active.id, path: "code-loop"), "an active run starts expanded")

        panel.sidebar.setNodeExpanded(run: active.id, path: "code-loop", false)
        runner.update(active.id) { r in
            r.executions["plan"]?.state = .done
            r.executions["code-loop"] = NodeExecution(key: "code-loop", nodeID: "code-loop", state: .running, pass: 1)
            r.executions["code-loop[1]/implement"] = NodeExecution(key: "code-loop[1]/implement", nodeID: "implement",
                                                                  state: .running)
        }
        XCTAssertFalse(panel.sidebar.isNodeExpanded(run: active.id, path: "code-loop"), "the user's collapse is kept")
        XCTAssertEqual(panel.sidebar.nodeRowTexts(active.id), ["✓ plan", "◐ code-loop  pass 1 of 3", "  ◐ implement"])

        panel.sidebar.setNodeExpanded(run: active.id, path: "code-loop", true)
        runner.update(active.id) { $0.executions["code-loop[1]/implement"]?.state = .done }
        XCTAssertTrue(panel.sidebar.isNodeExpanded(run: active.id, path: "code-loop"))
    }

    func testDeletingARunRemovesItsWorktreeAfterItsViewIsGone() async throws {
        let anchor = UUID()
        var doomed = run("Doomed", minutesAgo: 1)
        doomed.anchorSession = anchor
        doomed.worktree = projectRoot.appendingPathComponent("wt").path
        let store = WorkflowStore(directory: projectRoot.appendingPathComponent("store"))
        try store.save(doomed)
        let git = FakeGit()
        git.holdSetWritable = true // the deletion waits here until released
        let runner = makeRunner(store: store, host: FakeSessionHost(workspaceRoot: projectRoot.appendingPathComponent("ws")),
                                git: git)
        let panel = WorkflowsPanel(runner: runner, library: library(), git: git)
        var removed: [UUID] = []
        panel.onDeleted = { if let anchor = $0.anchor, $0.removeWorktree { removed.append(anchor) } }
        panel.select(run: doomed.id)
        weak var shown: RunView?
        autoreleasepool {
            shown = panel.runView
            shown?.confirmDelete = { $0(true) }
            shown?.tapDelete()
        }
        for _ in 0..<50 where git.pendingSetWritable.isEmpty { await settle() }
        XCTAssertEqual(git.pendingSetWritable.count, 1)

        // The run view goes away while the deletion is under way.
        autoreleasepool { panel.select(recipe: "builtIn/investigate") }
        XCTAssertNil(panel.runView)
        XCTAssertNil(shown, "nothing else holds the run's view")

        git.releaseSetWritable()
        for _ in 0..<50 where removed.isEmpty { await settle() }
        XCTAssertNil(runner.run(doomed.id))
        XCTAssertEqual(removed, [anchor], "the worktree is removed even though the run's view is gone")
    }

    func testStatusTextFormats() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let loop = WorkflowNode.loop(RepeatNode(id: "code-loop", steps: [step("implement")], maxIterations: 3))
        let approve = WorkflowNode.approval(ApprovalNode(id: "approve-spec", title: "Approve spec", artifacts: ["spec"], reviseStep: "plan"))
        var r = WorkflowRun(title: "Coupons", slug: "coupons", recipe: recipe(step("plan"), loop, approve), recipeText: "",
                            recipeScope: .project, inputs: [:], agents: [:], baseCommit: "b", createdAt: start,
                            updatedAt: start.addingTimeInterval(12 * 60 + 59), status: .running)
        r.executions["code-loop"] = NodeExecution(key: "code-loop", nodeID: "code-loop", state: .running, pass: 2)
        r.executions["code-loop[2]/implement"] = NodeExecution(key: "code-loop[2]/implement", nodeID: "implement",
                                                              state: .running)
        XCTAssertEqual(WorkflowStyle.statusText(r), "Running · code-loop pass 2 of 3")
        r.executions = ["plan": NodeExecution(key: "plan", nodeID: "plan", state: .running)]
        XCTAssertEqual(WorkflowStyle.statusText(r), "Running · plan")

        r.status = .needsUser(.approval)
        r.executions = ["approve-spec": NodeExecution(key: "approve-spec", nodeID: "approve-spec", state: .needsUser,
                                                      needs: .approval)]
        XCTAssertEqual(WorkflowStyle.statusText(r), "Needs you · Approve spec")
        r.status = .completed
        XCTAssertEqual(WorkflowStyle.statusText(r), "Ready to finish · 12 min")
        r.updatedAt = start.addingTimeInterval(59)
        XCTAssertEqual(WorkflowStyle.statusText(r), "Ready to finish · <1 min")
        r.status = .failed("boom")
        XCTAssertEqual(WorkflowStyle.statusText(r), "Failed · boom")
        r.status = .paused("Interrupted by quit")
        XCTAssertEqual(WorkflowStyle.statusText(r), "Paused · Interrupted by quit")
        r.status = .stopped
        XCTAssertEqual(WorkflowStyle.statusText(r), "Stopped")
        r.status = .finished("Merged")
        XCTAssertEqual(WorkflowStyle.statusText(r), "Finished · Merged")

        XCTAssertEqual([NodeState.pending, .running, .needsUser, .done, .failed, .cancelled].map(WorkflowStyle.glyph(for:)),
                       ["○", "◐", "▲", "✓", "✗", "■"])
        XCTAssertEqual(WorkflowStyle.verdictText(.changesRequested).0, "Changes requested")
        XCTAssertEqual(WorkflowStyle.verdictText(nil).0, "No verdict")
    }
}
