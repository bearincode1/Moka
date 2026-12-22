import XCTest
import AppKit
import MokaCodeReview
@testable import MokaWorkflows

@MainActor
final class RunViewMapTests: XCTestCase {
    private var root: URL!
    private var store: WorkflowStore!
    private let sample = recipe(step("a"), mapLoop("loop", step("b"), step("c")), mapGate("gate", revise: "a"))

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("wfrunmap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = WorkflowStore(directory: root.appendingPathComponent("store"))
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    /// `a` done; the loop in its second pass: pass 1 asked for changes, in pass 2 `b` runs.
    private func loopRun(status: RunStatus = .running) -> WorkflowRun {
        var run = mapRun(sample, [
            ("a", "a", .done, nil), ("loop", "loop", .running, nil),
            ("loop[1]/b", "b", .done, nil), ("loop[1]/c", "c", .done, .changesRequested),
            ("loop[2]/b", "b", .running, nil),
        ], status: status)
        run.executions["loop"]?.pass = 2
        return run
    }

    private func view(_ run: WorkflowRun) throws -> (RunView, WorkflowRunner) {
        try store.save(run)
        let runner = makeRunner(store: store, host: FakeSessionHost(workspaceRoot: root.appendingPathComponent("ws")))
        let view = RunView(runner: runner, runID: run.id, git: FakeGit())
        view.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        view.layoutSubtreeIfNeeded()
        return (view, runner)
    }

    func testTabsAreStepsMapActivity() {
        XCTAssertEqual(RunView.tabTitles, ["Steps", "Map", "Activity"])
    }

    func testOpensOnSteps() throws {
        let (view, _) = try view(loopRun())
        XCTAssertEqual(view.selectedTab, 0)
        XCTAssertTrue(view.map.isHidden)
        XCTAssertFalse(view.outline.isHidden)
    }

    func testMapTabShowsMapAndDetail() throws {
        let (view, _) = try view(loopRun())
        view.selectTab(1)
        XCTAssertFalse(view.map.isHidden)
        XCTAssertTrue(view.outline.isHidden)
        view.map.click("a")
        XCTAssertEqual(view.outline.selectedNodeID, "a")
        XCTAssertEqual(view.map.selectedNodeID, "a")
        XCTAssertEqual(view.shownExecutionKey, "a")
        XCTAssertNotNil(view.detailView)
        // The map lies above the detail, however wide the panel (inside the body's Folio margins).
        view.layoutSubtreeIfNeeded()
        let margins = RunView.bodyInsets.left + RunView.bodyInsets.right
        XCTAssertEqual(view.map.frame.width, view.bounds.width - margins, accuracy: 1)
        XCTAssertLessThanOrEqual(view.map.frame.height, view.bounds.height / 2)
        view.selectTab(0)
        XCTAssertTrue(view.map.isHidden)
        XCTAssertEqual(view.outline.selectedNodeID, "a", "the selection is shared")
    }

    /// The Map and Steps tabs share one split; the heights and widths the user gives them hold through tab switches,
    /// window resizes and run updates.
    func testTheUsersDividersHoldOnBothTabs() throws {
        let run = loopRun()
        try store.save(run)
        let suite = "RunViewMapTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let runner = makeRunner(store: store, host: FakeSessionHost(workspaceRoot: root.appendingPathComponent("ws")))
        let view = RunView(runner: runner, runID: run.id, git: FakeGit(), defaults: defaults)
        view.frame = NSRect(x: 0, y: 0, width: 1000, height: 900)
        view.layoutSubtreeIfNeeded()
        view.split.dragForTesting(by: 90)
        let steps = view.split.firstLength

        view.selectTab(1)
        view.layoutSubtreeIfNeeded()
        let automatic = view.map.frame.height
        view.split.dragForTesting(by: 130)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.map.frame.height, automatic + 130, accuracy: 1, "taller than the picture when the user wants it")
        runner.update(run.id) { $0.executions["loop[2]/b"]?.state = .done }
        view.setFrameSize(NSSize(width: 1100, height: 900))
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.map.frame.height, automatic + 130, accuracy: 1)
        view.split.dragForTesting(by: -200)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.map.frame.height, max(80, automatic - 70), accuracy: 1, "and shorter")

        view.selectTab(0)
        view.setFrameSize(NSSize(width: 1000, height: 900))
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.split.firstLength, steps, accuracy: 1)
        view.setFrameSize(NSSize(width: 600, height: 900)); view.layoutSubtreeIfNeeded()
        XCTAssertFalse(view.split.sideBySide)
        view.setFrameSize(NSSize(width: 1000, height: 900)); view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.split.firstLength, steps, accuracy: 1, "a narrow window for a while does not reset it")
    }

    func testMapFollowsRunState() throws {
        let run = loopRun()
        let (view, runner) = try view(run)
        XCTAssertEqual(view.map.content(of: "a")?.tone, .done)
        XCTAssertEqual(view.map.content(of: "loop")?.detail, "pass 2 of 3")
        runner.update(run.id) { $0.executions["loop[2]/b"]?.state = .running }
        XCTAssertEqual(view.map.content(of: "b")?.tone, .running)
        runner.update(run.id) { $0.executions["loop[2]/b"]?.state = .done }
        XCTAssertEqual(view.map.content(of: "b")?.tone, .done)
    }

    func testMapFollowsChosenPass() throws {
        let (view, _) = try view(loopRun())
        view.selectTab(1)
        XCTAssertEqual(view.map.content(of: "c")?.tone, .plain, "not reached in pass 2")
        view.select(node: "c")
        view.outline.choosePass(1, forRepeat: "loop")
        XCTAssertEqual(view.map.content(of: "c")?.tone, .bad)
        XCTAssertEqual(view.map.content(of: "loop")?.detail, "pass 1 of 3")
        XCTAssertEqual(view.shownExecutionKey, "loop[1]/c")
    }

    func testWaitingNodeSelectedOnMap() throws {
        let run = loopRun()
        let (view, runner) = try view(run)
        view.selectTab(1)
        runner.update(run.id) { r in
            r.status = .needsUser(.sessionWaiting)
            r.executions["loop[2]/b"]?.state = .needsUser
            r.executions["loop[2]/b"]?.needs = .sessionWaiting
        }
        XCTAssertEqual(view.map.selectedNodeID, "b")
        XCTAssertEqual(view.map.content(of: "b")?.tone, .needsYou)
        XCTAssertEqual(view.selectedTab, 1, "the tab stays")
    }

    func testActivityStillWorks() throws {
        var run = loopRun()
        run.events = [RunEvent(at: Date(timeIntervalSince1970: 1_700_000_000), text: "● a started", level: "info")]
        let (view, _) = try view(run)
        view.selectTab(1)
        view.selectTab(2)
        XCTAssertEqual(view.selectedTab, 2)
        XCTAssertTrue(view.activityText.contains("a started"))
        view.selectTab(1)
        XCTAssertFalse(view.map.isHidden, "back on the map")
        view.selectTab(0)
        XCTAssertFalse(view.outline.isHidden)
    }

    /// A click as the window delivers it: the map's canvas is what lies under the point, and its mouse-down selects
    /// the node there. (An off-screen test window does not dispatch `sendEvent` mouse events, so the event goes to the
    /// hit view directly.) Assistive clients find the same node at that point.
    func testClickAtANodeSelectsIt() throws {
        let (view, _) = try view(loopRun())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.selectTab(1)
        view.layoutSubtreeIfNeeded()
        let point = try XCTUnwrap(view.map.windowPoint(of: "c"))
        let hit = try XCTUnwrap(view.hitTest(view.superview?.convert(point, from: nil) ?? point))
        XCTAssertTrue(hit.isDescendant(of: view.map), "nothing lies over the map")
        XCTAssertTrue(hit.acceptsFirstMouse(for: nil), "a click selects in a window that is not active too")
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                     clickCount: 1, pressure: 1))
        hit.mouseDown(with: event)
        XCTAssertEqual(view.map.selectedNodeID, "c")
        XCTAssertEqual(view.outline.selectedNodeID, "c")

        let element = view.map.accessibilityHitTest(window.convertPoint(toScreen: point)) as? NSAccessibilityElement
        XCTAssertEqual(element?.accessibilityLabel()?.hasPrefix("c, step"), true)
        XCTAssertEqual(element?.isAccessibilitySelected(), true)
        window.contentView = nil
        window.close()
    }
}
