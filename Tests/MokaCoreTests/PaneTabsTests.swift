import XCTest
@testable import MokaCore

final class PaneTabsTests: XCTestCase {
    private func open(_ tabs: String...) -> PaneTabs {
        var p = PaneTabs()
        tabs.forEach { p.open($0) }
        return p
    }

    func testANewTabGoesAfterTheSelectedOne() {
        var p = open("a", "b", "c")
        p.select("a", in: 0)
        p.open("d")
        XCTAssertEqual(p.tabs(in: 0), ["a", "d", "b", "c"])
        XCTAssertEqual(p.current, "d")
        p.open("b")
        XCTAssertEqual(p.tabs(in: 0).count, 4, "open already")
        XCTAssertEqual(p.current, "b")
    }

    func testSplitShowsTheTabInBothPanesAndMoveTakesIt() throws {
        var copy = open("a", "b")
        let right = try XCTUnwrap(copy.split(0, at: .right, with: "b", move: false))
        XCTAssertEqual(copy.tabs(in: 0), ["a", "b"])
        XCTAssertEqual(copy.tabs(in: right), ["b"])
        XCTAssertEqual(copy.focused, right)

        var move = open("a", "b")
        let below = try XCTUnwrap(move.split(0, at: .bottom, with: "b", move: true))
        XCTAssertEqual(move.tabs(in: 0), ["a"])
        XCTAssertEqual(move.selected(in: 0), "a")
        XCTAssertEqual(move.tabs(in: below), ["b"])
    }

    func testSplittingTheRightPaneToTheRightGoesFurtherRight() throws {
        // With two fixed panes this sent the file back to the left one.
        var p = open("a", "b", "c")
        let second = try XCTUnwrap(p.split(0, at: .right, with: "c", move: false))
        let third = try XCTUnwrap(p.split(second, at: .right, with: "c", move: false))
        XCTAssertEqual(p.tree.panes, [0, second, third])
    }

    func testMovingTheOnlyTabStillSplits() throws {
        var p = open("a")
        let right = try XCTUnwrap(p.split(0, at: .right, with: "a", move: true))
        XCTAssertEqual(p.tabs(in: 0), ["a"], "no empty pane is left behind")
        XCTAssertEqual(p.tabs(in: right), ["a"])
    }

    func testClosingTheLastTabOfAnyPaneClosesThePane() throws {
        var p = open("a", "b")
        let right = try XCTUnwrap(p.split(0, at: .right, with: "b", move: true))
        p.close("a", in: 0)
        XCTAssertEqual(p.tree.panes, [right], "the first pane goes as well as the second")
        XCTAssertEqual(p.focused, right)
        p.close("b", in: right)
        XCTAssertEqual(p.tree.panes, [right], "one pane always stays")
        XCTAssertNil(p.current)
        p.open("c")
        XCTAssertEqual(p.current, "c")
    }

    func testClosingInOnePaneLeavesTheOther() throws {
        var p = open("a", "b")
        let right = try XCTUnwrap(p.split(0, at: .right, with: "a", move: false))
        p.close("a", in: 0)
        XCTAssertTrue(p.isOpen("a"))
        XCTAssertEqual(p.panes(showing: "a"), [right])
    }

    func testClosingSelectsTheTabThatTakesItsPlace() {
        var p = open("a", "b", "c")
        p.select("b", in: 0)
        p.close("b", in: 0)
        XCTAssertEqual(p.current, "c")
        p.close("c", in: 0)
        XCTAssertEqual(p.current, "a")
    }

    func testMoveReordersAndCrossesPanes() throws {
        var p = open("a", "b", "c")
        p.move("a", from: 0, to: 0, at: 3)
        XCTAssertEqual(p.tabs(in: 0), ["b", "c", "a"])
        p.move("a", from: 0, to: 0, at: 1)
        XCTAssertEqual(p.tabs(in: 0), ["b", "a", "c"])
        let right = try XCTUnwrap(p.split(0, at: .right, with: "c", move: true))
        p.move("a", from: 0, to: right, at: 0)
        XCTAssertEqual(p.tabs(in: right), ["a", "c"])
        XCTAssertEqual(p.current, "a")
        p.move("b", from: 0, to: right)
        XCTAssertEqual(p.tree.panes, [right], "moving the last tab out closes the pane")
        XCTAssertEqual(p.tabs(in: right), ["a", "c", "b"])
    }

    func testUnsplitKeepsEveryTabOnceAndTheOneInFront() throws {
        var p = open("a", "b", "c")
        let right = try XCTUnwrap(p.split(0, at: .right, with: "c", move: true))
        p.split(right, at: .bottom, with: "a", move: false)
        p.unsplit()
        XCTAssertFalse(p.tree.isSplit)
        XCTAssertEqual(Set(p.tabs(in: p.focused)), ["a", "b", "c"])
        XCTAssertEqual(p.tabs(in: p.focused).count, 3)
        XCTAssertEqual(p.current, "a")
    }

    func testRevealPrefersTheFocusedPane() throws {
        var p = open("a", "b")
        let right = try XCTUnwrap(p.split(0, at: .right, with: "a", move: false))
        p.reveal("a"); XCTAssertEqual(p.focused, right)
        p.reveal("b"); XCTAssertEqual(p.focused, 0)
        p.reveal("a"); XCTAssertEqual(p.focused, 0)
        p.reveal("new"); XCTAssertEqual(p.tabs(in: 0), ["a", "new", "b"])
    }

    func testSavedStateDropsMissingFilesAndTheirPanes() throws {
        var p = open("a", "b", "gone")
        p.split(0, at: .right, with: "gone", move: true)
        var back = try JSONDecoder().decode(PaneTabs.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(back, p)
        XCTAssertTrue(back.isConsistent)
        back.keep(only: ["a", "b"])
        XCTAssertFalse(back.tree.isSplit)
        XCTAssertEqual(back.tabs(in: 0), ["a", "b"])
        XCTAssertTrue(back.isConsistent)
    }

    func testAFileWithAnotherNameKeepsItsPlace() throws {
        var p = open("a", "b", "c")
        let right = try XCTUnwrap(p.split(0, at: .right, with: "b", move: false))
        p.rename("b", to: "z")
        XCTAssertEqual(p.tabs(in: 0), ["a", "z", "c"]); XCTAssertEqual(p.tabs(in: right), ["z"])
        XCTAssertEqual(p.current, "z"); XCTAssertEqual(p.focused, right)
        p.rename("z", to: "z")
        XCTAssertEqual(p.tabs(in: 0), ["a", "z", "c"])
        XCTAssertTrue(p.isConsistent)
    }
}
