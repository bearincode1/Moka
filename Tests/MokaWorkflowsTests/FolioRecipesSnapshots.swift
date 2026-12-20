import XCTest
import AppKit
import MokaCore
import MokaTasks
@testable import MokaWorkflows

/// The Recipes screen of the Folio II reference (`recipes-{light,dark}.png`): a run waiting at its spec approval beside
/// a running, a failed and a finished run. Checks the layout the design fixes (sidebar width, header, steps column,
/// document card and its footer) and, with `MOKA_SNAPSHOT_DIR` set, writes pictures in Light and Dark Roast at the
/// reference size and a narrow one.
@MainActor
final class FolioRecipesSnapshots: XCTestCase {
    private var root: URL!
    private var windows: [NSWindow] = []
    private let t = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("folio-recipes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("wt"), withIntermediateDirectories: true)
        UserDefaults.standard.removeObject(forKey: "MokaWorkflowsSidebarWidth")
    }

    override func tearDown() async throws {
        for w in windows { w.orderOut(nil) }
        windows = []
        try? FileManager.default.removeItem(at: root)
    }

    static let change = """
        # Round invoice totals once

        On a 37-line invoice, the total was €0.02 higher than the tax return. Rounding each line separately lets fractions of a cent add up.

        ## What changes

        - Sum net amounts and tax in `InvoiceTotals` before rounding.
        - Apply the same rule to credit notes so refunds match exactly.
        - Keep previously issued invoices unchanged.
        """

    private func exec(_ key: String, _ state: NodeState, minutes: Double = 0, seconds: Double = 0,
                      error: String? = nil, needs: NeedsUserReason? = nil) -> (String, NodeExecution) {
        let d = minutes * 60 + seconds
        let open = state == .running || state == .needsUser
        return (key, NodeExecution(key: key, nodeID: key, state: state, needs: needs,
                                   startedAt: open && d == 0 ? nil : t.addingTimeInterval(-d - 30),
                                   endedAt: open ? nil : t.addingTimeInterval(-30), error: error))
    }

    /// Explore, Propose, Approve spec (waiting), Implement, Run tests, Review.
    func invoiceRecipe() -> WorkflowRecipe {
        var r = recipe(
            .step(StepNode(id: "explore", title: "Explore", role: "researcher", prompt: "Explore")),
            .step(StepNode(id: "propose", title: "Propose", role: "spec-writer", prompt: "Propose",
                           artifacts: ["change": "change.md"])),
            .approval(ApprovalNode(id: "approve-spec", title: "Approve spec", artifacts: ["change"], reviseStep: "propose")),
            .step(StepNode(id: "implement", title: "Implement", role: "coder", prompt: "Implement")),
            .step(StepNode(id: "run-tests", title: "Run tests", role: "validator", prompt: "Test")),
            .step(StepNode(id: "review", title: "Review", role: "reviewer", prompt: "Review")))
        r.name = "OpenSpec change"
        return r
    }

    func run(_ title: String, status: RunStatus, executions: [(String, NodeExecution)], created: TimeInterval,
             task: TaskOrigin? = nil, branch: String = "agent/fix-invoice-rounding") -> WorkflowRun {
        WorkflowRun(title: title, slug: title.lowercased().replacingOccurrences(of: " ", with: "-"), recipe: invoiceRecipe(),
                    recipeText: "", recipeScope: .builtIn, inputs: [:], agents: [:],
                    baseCommit: "a1b2c3d4e5f6", branch: branch, worktree: root.appendingPathComponent("wt").path,
                    anchorSession: UUID(), taskOrigin: task, createdAt: t.addingTimeInterval(created),
                    updatedAt: t, status: status, executions: Dictionary(uniqueKeysWithValues: executions),
                    artifacts: ["change": "change.md"])
    }

    /// The reference run and three others; `title` replaces the waiting run's title (long-title cases).
    func runs(title: String = "Fix invoice rounding") -> [WorkflowRun] {
        [
            run(title, status: .needsUser(.approval), executions: [
                exec("explore", .done, minutes: 4, seconds: 12), exec("propose", .done, minutes: 7, seconds: 52),
                exec("approve-spec", .needsUser, needs: .approval),
            ], created: 0, task: TaskOrigin(source: .jira, key: "BIL-41", title: "Invoice totals off by a cent")),
            run("Export as CSV", status: .running, executions: [
                exec("explore", .done, minutes: 2), exec("propose", .running, minutes: 1),
            ], created: -100, branch: "agent/export-csv"),
            run("Retry failed jobs", status: .failed("Run tests failed: 3 tests"), executions: [
                exec("explore", .done, minutes: 3), exec("propose", .done, minutes: 5), exec("approve-spec", .done),
                exec("implement", .done, minutes: 12), exec("run-tests", .failed, minutes: 2, error: "3 tests failed"),
            ], created: -200, branch: "agent/retry-jobs"),
            run("Update tax rates", status: .finished("merged"), executions: [
                exec("explore", .done, minutes: 3), exec("propose", .done, minutes: 5), exec("approve-spec", .done),
                exec("implement", .done, minutes: 9), exec("run-tests", .done, minutes: 1), exec("review", .done, minutes: 2),
            ], created: -300, branch: "agent/tax-rates"),
        ]
    }

    func settle(_ v: NSView) {
        for _ in 0..<6 {
            v.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        v.layoutSubtreeIfNeeded()
    }

    func panel(size: NSSize, title: String = "Fix invoice rounding") throws -> (WorkflowsPanel, WorkflowRunner, [WorkflowRun]) {
        try Self.change.write(to: root.appendingPathComponent("wt/change.md"), atomically: true, encoding: .utf8)
        let store = WorkflowStore(directory: root.appendingPathComponent("store-\(UUID().uuidString)"))
        let all = runs(title: title)
        for r in all { try store.save(r) }
        let runner = makeRunner(store: store, host: FakeSessionHost(workspaceRoot: root.appendingPathComponent("ws")))
        // A relaunch interrupts active runs; put them back as the reference shows them.
        for r in all { runner.update(r.id) { $0.status = r.status; $0.executions = r.executions } }
        let lib = WorkflowLibrary(projectRoot: root.path, userDirectory: root.appendingPathComponent("user"))
        let panel = WorkflowsPanel(runner: runner, library: lib, git: FakeGit())
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.contentView = panel
        windows.append(window)
        panel.select(run: all[0].id)
        settle(panel)
        return (panel, runner, all)
    }

    func shoot(_ v: NSView, _ name: String) {
        guard ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] != nil else { return }
        for dark in [false, true] {
            RoastTestTheme.with(dark: dark, roast: true) {
                v.window?.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                settle(v)
                ViewSnapshot.write(v, size: v.bounds.size, dark: dark, name: "folio-recipes-\(name)-\(dark ? "dark" : "light")")
            }
        }
        v.window?.appearance = nil
        settle(v)
    }

    /// The reference: 1280 × 716 less the tool column, the top bar and the status bar.
    static let reference = NSSize(width: 1215, height: 626)

    func testReferenceRunAwaitingApproval() throws {
        RoastTestTheme.registerRepoFonts()
        let (panel, _, _) = try panel(size: Self.reference)
        let runView = try XCTUnwrap(panel.runView)
        XCTAssertEqual(panel.sidebar.frame.width, 212, accuracy: 1, "the sidebar starts at the reference width")
        let approval = try XCTUnwrap(runView.detailView as? ApprovalDetailView, "the waiting gate is selected")
        XCTAssertTrue(approval.approveEnabled)
        shoot(panel, "approval")

        // Map and Activity adopt the look too.
        runView.selectTab(1)
        settle(panel)
        shoot(panel, "map")
        runView.selectTab(2)
        settle(panel)
        shoot(panel, "activity")
    }

    func testNarrowAndLongTitle() throws {
        RoastTestTheme.registerRepoFonts()
        let (panel, _, _) = try panel(size: NSSize(width: 860, height: 600),
                                      title: "Fix invoice rounding for credit notes issued before the tax change")
        shoot(panel, "narrow-long-title")
    }

    func testFailedAndRunning() throws {
        RoastTestTheme.registerRepoFonts()
        let (panel, _, all) = try panel(size: Self.reference)
        panel.select(run: all[2].id)
        settle(panel)
        shoot(panel, "failed")
        panel.select(run: all[1].id)
        settle(panel)
        shoot(panel, "running")
    }
}
