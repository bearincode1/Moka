import XCTest
import AppKit
import MokaAgents
import MokaCore
@testable import MokaWorkflows

/// The Workflows panel in a window with a real session transcript: switching a step's tabs keeps the layout (the panel,
/// the outline and the detail keep their frames), and snapshots of each tab for review (`MOKA_SNAPSHOT_DIR`).
@MainActor
final class WorkflowLookTests: XCTestCase {
    private var root: URL!
    private var windows: [NSWindow] = []
    private var managers: [SessionManager] = []

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("wflook-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("wt"), withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for w in windows { w.orderOut(nil) }
        windows = []
        managers = []
        try? FileManager.default.removeItem(at: root)
    }

    private func transcriptManager(session: UUID) -> SessionManager {
        let storeDir = root.appendingPathComponent("sessions")
        let store = SessionStore(directory: storeDir)
        var record = AgentSessionRecord(title: "requirements", profileID: "p", worktreePath: root.appendingPathComponent("wt").path,
                                        branch: "wf/coupon-codes", baseBranch: "main", status: .done)
        record.id = session
        store.save([record])
        let long = String(repeating: "averyveryverylongunbrokenidentifier_", count: 12)
        let events: [TranscriptEvent] = [
            .user(text: "Write the requirements for coupon codes.", attachments: []),
            .update(["sessionUpdate": "agent_thought_chunk", "content": ["type": "text", "text": "Reading the cart module first."]]),
            .update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text":
                "I read **CartController** and `CouponService`.\n\n```php\nreturn $this->coupons->apply($cart, $code); // \(long)\n```\n\n- codes are case-insensitive\n- one code per cart\n\n\(long)"]]),
            .update(["sessionUpdate": "tool_call", "toolCallId": "t1", "title": "Read src/Cart/\(long).php", "kind": "read",
                     "status": "completed", "locations": [["path": "src/Cart/CartController.php", "line": 12]]]),
            .update(["sessionUpdate": "tool_call", "toolCallId": "t2", "title": "Edit docs/requirements.md", "kind": "edit",
                     "status": "completed", "locations": [["path": "docs/requirements.md", "line": 1]],
                     "content": [["type": "diff", "path": root.appendingPathComponent("wt/docs/requirements.md").path,
                                  "oldText": "", "newText": "# Coupon codes\n\n\(long)\n"]]]),
        ]
        for e in events { store.appendTranscript(e.data(), session: session) }
        let m = SessionManager(projectRoot: root.path, store: store, settings: AppSettings(), projectSettings: ProjectSettings(),
                               profiles: [])
        managers.append(m)
        return m
    }

    private func designRun(session: UUID) -> WorkflowRun {
        let loop = WorkflowNode.loop(RepeatNode(
            id: "design-loop", steps: [step("design-draft", role: "designer"), step("design-review", role: "design-reviewer")],
            maxIterations: 3))
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        func exec(_ key: String, _ node: String, _ state: NodeState, verdict: Verdict? = nil, pass: Int? = nil,
                  session: UUID? = nil) -> (String, NodeExecution) {
            (key, NodeExecution(key: key, nodeID: node, state: state, sessionID: session, startedAt: t.addingTimeInterval(-300),
                                endedAt: state == .running ? nil : t.addingTimeInterval(-60), verdict: verdict, pass: pass))
        }
        var r = recipe(step("requirements", role: "spec-writer"), loop, step("implement"))
        r.name = "feature"
        return WorkflowRun(
            title: "Coupon codes", slug: "coupon-codes", recipe: r, recipeText: "", recipeScope: .project, inputs: [:],
            agents: ["spec-writer": ResolvedAgent(profileID: "claude", model: "Opus", warning: nil)],
            baseCommit: "a1b2c3d4e5f6a7b8", branch: "wf/coupon-codes", worktree: root.appendingPathComponent("wt").path,
            anchorSession: UUID(), createdAt: t, updatedAt: t, status: .running,
            executions: Dictionary(uniqueKeysWithValues: [
                exec("requirements", "requirements", .done, session: session),
                exec("design-loop", "design-loop", .running, pass: 2),
                exec("design-loop[1]/design-draft", "design-draft", .done),
                exec("design-loop[1]/design-review", "design-review", .done, verdict: .changesRequested),
                exec("design-loop[2]/design-draft", "design-draft", .running),
            ]))
    }

    private func settle(_ v: NSView) {
        for _ in 0..<4 {
            v.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        v.layoutSubtreeIfNeeded()
    }

    /// Snapshots `v` in Roast dark and light (the look the app's owner uses) and in the plain dark theme.
    private func snapshot(_ v: NSView, _ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] else { return }
        for (dark, roast) in [(true, true), (false, true), (true, false)] {
            RoastTestTheme.with(dark: dark, roast: roast) {
                v.window?.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                settle(v)
                guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
                v.cacheDisplay(in: v.bounds, to: rep)
                try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                let suffix = (roast ? "-roast" : "") + (dark ? "-dark" : "-light")
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: dir + "/wf-\(name)\(suffix).png"))
            }
        }
        v.window?.appearance = nil
        settle(v)
    }

    private func panel(width: CGFloat = 1100, height: CGFloat = 760) throws -> (WorkflowsPanel, NSWindow, WorkflowRun) {
        let session = UUID()
        let manager = transcriptManager(session: session)
        let run = designRun(session: session)
        let store = WorkflowStore(directory: root.appendingPathComponent("store"))
        try store.save(run)
        let runner = makeRunner(store: store, host: FakeSessionHost(workspaceRoot: root.appendingPathComponent("ws")))
        let lib = WorkflowLibrary(projectRoot: root.path, userDirectory: root.appendingPathComponent("user"))
        let panel = WorkflowsPanel(runner: runner, library: lib, git: FakeGit())
        panel.makeSessionView = { SessionTranscriptPane(manager: manager, sessionID: $0) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = panel
        windows.append(window)
        settle(panel)
        return (panel, window, run)
    }

    private func frame(_ v: NSView, in panel: NSView) -> NSRect { panel.convert(v.bounds, from: v) }

    func testSwitchingStepTabsKeepsTheLayout() throws {
        let (panel, window, run) = try panel()
        let runView = try XCTUnwrap(panel.runView)
        panel.select(run: run.id)
        runView.select(node: "requirements")
        settle(panel)
        let step = try XCTUnwrap(runView.detailView as? StepDetailView)
        let windowFrame = window.frame
        let outlineFrame = frame(runView.outline, in: panel)
        let detailFrame = frame(step, in: panel)
        let sidebarFrame = frame(panel.sidebar, in: panel)
        snapshot(panel, "run-output")

        for (tab, name) in [(1, "prompt"), (2, "transcript"), (3, "files"), (0, "output"), (2, "transcript-again")] {
            step.selectTab(tab)
            settle(panel)
            XCTAssertEqual(window.frame, windowFrame, "\(name): the window keeps its size")
            XCTAssertEqual(frame(panel.sidebar, in: panel), sidebarFrame, "\(name): the sidebar keeps its frame")
            XCTAssertEqual(frame(runView.outline, in: panel), outlineFrame, "\(name): the outline keeps its frame")
            XCTAssertEqual(frame(step, in: panel), detailFrame, "\(name): the detail keeps its frame")
            XCTAssertTrue(panel.bounds.contains(frame(step, in: panel)), "\(name): the detail stays inside the panel")
            snapshot(panel, "run-\(name)")
        }
        XCTAssertNotNil(step.shownSessionView, "the transcript is shown")
    }

    /// A running step with no output yet shows the heating pot (24 to under 48 pt) beside its note, until output arrives.
    func testRunningStepShowsTheHeatingPot() throws {
        let session = UUID()
        let manager = transcriptManager(session: session)
        let run = designRun(session: session)
        let store = WorkflowStore(directory: root.appendingPathComponent("store"))
        try store.save(run)
        let runner = makeRunner(store: store, host: FakeSessionHost(workspaceRoot: root.appendingPathComponent("ws")))
        let lib = WorkflowLibrary(projectRoot: root.path, userDirectory: root.appendingPathComponent("user"))
        let panel = WorkflowsPanel(runner: runner, library: lib, git: FakeGit())
        panel.makeSessionView = { SessionTranscriptPane(manager: manager, sessionID: $0) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 620),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = panel
        windows.append(window)
        settle(panel)
        let runView = try XCTUnwrap(panel.runView)
        panel.select(run: run.id)
        runner.update(run.id) { r in
            r.status = .running
            r.executions["design-loop[2]/design-draft"]?.state = .running
        }
        runView.select(node: "design-draft")
        settle(panel)
        let step = try XCTUnwrap(runView.detailView as? StepDetailView)
        XCTAssertEqual(step.placeholder.stringValue, "The step is working on it…")
        XCTAssertTrue(step.placeholder.working)
        XCTAssertTrue(step.placeholder.pot.isAnimating)
        XCTAssertEqual(step.placeholder.pot.variant, .pot)
        XCTAssertFalse(step.placeholder.pot.isHidden)
        snapshot(panel, "step-running")

        // Another tab's note is plain text: no pot.
        step.selectTab(StepDetailView.Tab.transcript.rawValue)
        settle(panel)
        XCTAssertFalse(step.placeholder.working)
        XCTAssertFalse(step.placeholder.pot.isAnimating)
        XCTAssertTrue(step.placeholder.pot.isHidden)
    }

    func testNarrowPanelKeepsTheLayoutOnTheTranscriptTab() throws {
        RoastTestTheme.registerRepoFonts()   // the app's own typeface, as in the running app, whatever ran before
        let (panel, window, run) = try panel(width: 760, height: 560)
        let runView = try XCTUnwrap(panel.runView)
        panel.select(run: run.id)
        runView.select(node: "requirements")
        settle(panel)
        let step = try XCTUnwrap(runView.detailView as? StepDetailView)
        let windowFrame = window.frame
        let detailFrame = frame(step, in: panel)
        step.selectTab(StepDetailView.Tab.transcript.rawValue)
        settle(panel)
        XCTAssertEqual(window.frame, windowFrame)
        XCTAssertEqual(frame(step, in: panel), detailFrame)
        snapshot(panel, "narrow-transcript")
    }

    func testOtherScreensSnapshots() throws {
        guard ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] != nil else { return }
        let (panel, _, run) = try panel()
        let runView = try XCTUnwrap(panel.runView)
        panel.select(run: run.id)
        runView.select(node: "design-loop")
        settle(panel)
        snapshot(panel, "run-loop")
        runView.select(node: "design-review")
        settle(panel)
        snapshot(panel, "run-review")
        if let entry = try? XCTUnwrap(WorkflowLibrary(projectRoot: root.path, userDirectory: root.appendingPathComponent("user"))
            .recipes.first) {
            panel.select(recipe: entry.id)
            settle(panel)
            snapshot(panel, "editor")
        }
    }
}
