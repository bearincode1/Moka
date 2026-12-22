import XCTest
@testable import MokaCore

final class PaneTreeTests: XCTestCase {
    func testSplittingPutsTheNewPaneOnTheSideAskedFor() {
        for (edge, order) in [(PaneTree.Edge.right, [0, 1]), (.bottom, [0, 1]), (.left, [1, 0]), (.top, [1, 0])] {
            var tree = PaneTree()
            XCTAssertEqual(tree.split(0, at: edge), 1)
            XCTAssertEqual(tree.panes, order, "\(edge)")
            guard case .split(let sideBySide, let fraction, _, _) = tree.root else { return XCTFail("not split") }
            XCTAssertEqual(sideBySide, edge == .left || edge == .right)
            XCTAssertEqual(fraction, 0.5)
        }
    }

    func testSplitsNestInBothDirections() throws {
        var tree = PaneTree()
        let right = try XCTUnwrap(tree.split(0, at: .right))
        let below = try XCTUnwrap(tree.split(right, at: .bottom))
        XCTAssertEqual(tree.panes, [0, right, below])
        XCTAssertEqual(tree.neighbor(of: 0, toward: .right), right)
        XCTAssertEqual(tree.neighbor(of: right, toward: .bottom), below)
        XCTAssertEqual(tree.neighbor(of: below, toward: .left), 0, "past the split that holds it")
        XCTAssertEqual(tree.neighbor(of: below, toward: .top), right)
        XCTAssertNil(tree.neighbor(of: 0, toward: .left))
        XCTAssertNil(tree.neighbor(of: 0, toward: .bottom))
    }

    func testRemovingAPaneGivesItsRoomToItsSibling() throws {
        var tree = PaneTree()
        let right = try XCTUnwrap(tree.split(0, at: .right))
        let below = try XCTUnwrap(tree.split(right, at: .bottom))
        XCTAssertEqual(tree.remove(0), right, "the first pane can go too")
        XCTAssertEqual(tree.panes, [right, below])
        XCTAssertEqual(tree.remove(below), right)
        XCTAssertEqual(tree.root, .pane(right))
        XCTAssertNil(tree.remove(right), "the last pane stays")
        XCTAssertEqual(tree.panes, [right])
    }

    func testIdsOfLivingPanesAreNeverGivenAgain() throws {
        var tree = PaneTree()
        let a = try XCTUnwrap(tree.split(0, at: .right))
        tree.remove(0)
        let b = try XCTUnwrap(tree.split(a, at: .right))
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(Set(tree.panes).count, 2)
    }

    func testNextGoesRound() throws {
        var tree = PaneTree()
        XCTAssertNil(tree.next(after: 0))
        let a = try XCTUnwrap(tree.split(0, at: .right))
        XCTAssertEqual(tree.next(after: 0), a)
        XCTAssertEqual(tree.next(after: a), 0)
    }

    func testRotateAndFractionTouchOnlyTheirSplit() throws {
        var tree = PaneTree()
        let right = try XCTUnwrap(tree.split(0, at: .right))
        tree.split(right, at: .bottom)
        tree.setFraction(0.3, at: [])
        tree.setFraction(0.7, at: [true])
        tree.setFraction(0.9, at: [false])   // a pane, not a split
        tree.rotateSplit(holding: right)
        guard case .split(true, 0.3, .pane(0), .split(true, 0.7, _, _)) = tree.root else { return XCTFail("\(tree.root)") }
    }

    func testSurvivesSaving() throws {
        var tree = PaneTree()
        let right = try XCTUnwrap(tree.split(0, at: .right))
        tree.split(right, at: .top)
        tree.setFraction(0.25, at: [])
        XCTAssertEqual(try JSONDecoder().decode(PaneTree.self, from: JSONEncoder().encode(tree)), tree)
    }
}
