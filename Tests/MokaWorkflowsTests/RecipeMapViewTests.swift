import XCTest
import AppKit
@testable import MokaWorkflows

func mapKey(_ code: UInt16) -> NSEvent {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                     characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
}

@MainActor
final class RecipeMapViewTests: XCTestCase {
    private let sample = recipe(step("a"), mapLoop("loop", step("b"), mapPar("par", step("c"), step("d"))), mapGate("gate"))

    private func map(_ r: WorkflowRecipe? = nil) -> (RecipeMapView, () -> [String]) {
        let view = RecipeMapView(frame: NSRect(x: 0, y: 0, width: 900, height: 300))
        view.update(recipe: r ?? sample)
        var chosen: [String] = []
        view.onSelect = { chosen.append($0) }
        return (view, { chosen })
    }

    func testNodesInReadingOrder() {
        let (view, _) = map()
        XCTAssertEqual(view.nodeIDs, ["a", "loop", "b", "par", "c", "d", "gate"])
        XCTAssertEqual(view.emptyText, "")
    }

    func testClickSelectsAndReports() {
        let (view, chosen) = map()
        view.click("b")
        XCTAssertEqual(chosen(), ["b"])
        XCTAssertNil(view.selectedNodeID)   // the owner sets it
    }

    func testSettingSelectionDoesNotReport() {
        let (view, chosen) = map()
        view.selectedNodeID = "c"
        XCTAssertEqual(chosen(), [])
        XCTAssertEqual(view.selectedNodeID, "c")
    }

    func testArrowKeysWalkBlocksIncludingContainers() {
        let (view, chosen) = map()
        view.onSelect = { [weak view] id in view?.selectedNodeID = id }
        view.sendKey(mapKey(124))                    // → with nothing selected: the first
        XCTAssertEqual(view.selectedNodeID, "a")
        view.sendKey(mapKey(124))
        XCTAssertEqual(view.selectedNodeID, "loop")
        view.sendKey(mapKey(125))                    // ↓
        XCTAssertEqual(view.selectedNodeID, "b")
        view.sendKey(mapKey(123))                    // ←
        XCTAssertEqual(view.selectedNodeID, "loop")
        view.sendKey(mapKey(119))                    // End
        XCTAssertEqual(view.selectedNodeID, "gate")
        view.sendKey(mapKey(124))                    // past the end: stays
        XCTAssertEqual(view.selectedNodeID, "gate")
        view.sendKey(mapKey(115))                    // Home
        XCTAssertEqual(view.selectedNodeID, "a")
        _ = chosen
    }

    func testReturnCallsOnReturn() {
        let (view, _) = map()
        var returned = 0
        view.onReturn = { returned += 1 }
        view.sendKey(mapKey(36))
        XCTAssertEqual(returned, 1)
    }

    func testNotInteractiveIgnoresClicksAndKeys() {
        let (view, chosen) = map()
        view.isInteractive = false
        view.click("a")
        view.sendKey(mapKey(124))
        XCTAssertEqual(chosen(), [])
        XCTAssertFalse(view.acceptsFirstResponder)
        let children = view.accessibilityChildren() as? [NSAccessibilityElement] ?? []
        XCTAssertEqual(children.first?.accessibilityRole(), .staticText)
    }

    func testAccessibilityChildren() {
        let (view, chosen) = map()
        view.selectedNodeID = "b"
        let children = view.accessibilityChildren() as? [NSAccessibilityElement] ?? []
        XCTAssertEqual(children.count, 7)
        XCTAssertEqual(children.map { $0.accessibilityLabel() ?? "" }.prefix(3),
                       ["a, step, coder", "loop, loop, up to 3 passes", "b, step, coder"])
        XCTAssertEqual(children.map { $0.isAccessibilitySelected() }, [false, false, true, false, false, false, false])
        XCTAssertEqual(children[0].accessibilityRole(), .button)
        XCTAssertTrue(children[4].accessibilityPerformPress())
        XCTAssertEqual(chosen(), ["c"])
        XCTAssertEqual(view.accessibilityLabel(), "Recipe map")
    }

    func testEmptyRecipeText() {
        let (view, _) = map(WorkflowRecipe(version: 1, name: "e", description: nil, inputs: [:], steps: []))
        XCTAssertEqual(view.emptyText, "No steps yet.")
        XCTAssertEqual(view.nodeIDs, [])
        XCTAssertGreaterThan(view.intrinsicContentSize.height, 0)
    }

    func testBoxSizeClamps() {
        XCTAssertEqual(RecipeMapView.boxSize(title: "", detail: "").width, 96)
        XCTAssertEqual(RecipeMapView.boxSize(title: String(repeating: "long title ", count: 8), detail: "").width, 160)
        XCTAssertEqual(RecipeMapView.boxSize(title: "a", detail: "b").height, 42)
    }

    func testIntrinsicHeightCapped() {
        let view = RecipeMapView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        view.update(recipe: WorkflowRecipe(version: 1, name: "r", description: nil, inputs: [:],
                                           steps: (1...30).map { step("s\($0)") }))
        XCTAssertGreaterThan(view.intrinsicContentSize.height, 200)
        view.maxHeight = 120
        XCTAssertEqual(view.intrinsicContentSize.height, 120)
    }

    func testSelectionOfMissingNodeClears() {
        let (view, _) = map()
        view.selectedNodeID = "gate"
        view.update(recipe: recipe(step("a")))
        XCTAssertNil(view.selectedNodeID)
    }

    func testRunStateReachesTheBlocks() {
        let (view, _) = map()
        view.update(recipe: sample, run: mapRun(sample, [("a", "a", .running, nil)]))
        XCTAssertEqual(view.content(of: "a")?.tone, .running)
        XCTAssertEqual(view.content(of: "a")?.detail, "running")
    }

    /// A pane that was collapsed to nothing and opened again (as at launch): the picture and the clicks still agree.
    func testClicksLandAfterThePaneWasCollapsed() throws {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 300))
        let view = RecipeMapView(frame: host.bounds)
        view.autoresizingMask = [.width, .height]
        host.addSubview(view)
        view.update(recipe: sample)
        var chosen: [String] = []
        view.onSelect = { chosen.append($0) }
        for size in [NSSize.zero, NSSize(width: 0, height: 120), NSSize(width: 900, height: 300)] {
            host.setFrameSize(size)
            view.frame = host.bounds
            host.layoutSubtreeIfNeeded()
        }
        let point = try XCTUnwrap(view.windowPoint(of: "gate"))
        XCTAssertTrue(host.bounds.contains(point), "the node is inside the pane: \(point)")
        let hit = try XCTUnwrap(host.hitTest(point))
        XCTAssertTrue(hit.isDescendant(of: view))
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                                     windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        hit.mouseDown(with: event)
        XCTAssertEqual(chosen, ["gate"])
    }

    /// VoiceOver's cursor follows a block when the picture scrolls.
    func testAccessibilityFramesFollowTheScroll() throws {
        let view = RecipeMapView(frame: NSRect(x: 0, y: 0, width: 300, height: 120))
        view.update(recipe: WorkflowRecipe(version: 1, name: "r", description: nil, inputs: [:],
                                           steps: (1...30).map { step("s\($0)") }))
        view.layoutSubtreeIfNeeded()
        func top() throws -> CGFloat {
            let first = try XCTUnwrap((view.accessibilityChildren() as? [NSAccessibilityElement])?.first)
            return first.accessibilityFrameInParentSpace().minY
        }
        let before = try top()
        view.scrollForTesting(by: 60)
        XCTAssertEqual(abs(try top() - before), 60, accuracy: 0.5)
    }

    /// What an assistive client finds under a point, asked the way it asks: through the window.
    func testWindowHitTestFindsTheBlock() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        let view = RecipeMapView(frame: NSRect(x: 0, y: 0, width: 900, height: 300))
        window.contentView = view
        view.update(recipe: sample)
        view.layoutSubtreeIfNeeded()
        let point = window.convertPoint(toScreen: try XCTUnwrap(view.windowPoint(of: "gate")))
        let found = try XCTUnwrap(window.accessibilityHitTest(point) as? NSAccessibilityElement)
        XCTAssertEqual(found.accessibilityLabel(), "gate, approval gate")
    }
}
