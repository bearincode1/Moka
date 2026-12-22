import XCTest
import AppKit
@testable import MokaCore
@testable import MokaEditor
@testable import MokaApp

/// The bottom tools: their shared tabs, what they say with nothing to show, and which buttons can be pressed when.
@MainActor final class ToolPanelTests: XCTestCase {
    private func all<T: NSView>(_ type: T.Type, in v: NSView) -> [T] {
        ((v as? T).map { [$0] } ?? []) + v.subviews.flatMap { all(type, in: $0) }
    }

    func testTestsAndProblemsKeepTheTabsOfTheTerminal() {
        let dock = ToolDock(anchor: .bottom)
        var picked: [StatusBar.Tool] = []
        dock.onSelectTool = { picked.append($0) }
        dock.show(.tests, view: NSView())
        XCTAssertEqual(dock.tabsForTesting?.buttons.map(\.title), ["Terminal", "Tests", "Problems"])
        XCTAssertEqual(dock.tabsForTesting?.selectedIndex, 1)
        dock.show(.problems, view: NSView())
        XCTAssertEqual(dock.tabsForTesting?.selectedIndex, 2)
        dock.tabsForTesting?.buttons[0].performClick(nil)
        XCTAssertEqual(picked, [.terminal])
        XCTAssertEqual(dock.tabsForTesting?.selectedIndex, 2, "the tab moves when the tool does")
        dock.show(.find, view: NSView())
        XCTAssertNil(dock.tabsForTesting, "other tools keep their title")
        let side = ToolDock(anchor: .right)
        side.show(.tests, view: NSView())
        XCTAssertNil(side.tabsForTesting)
    }

    func testEveryDockCanBeHiddenFromItsHeader() {
        for (anchor, tool) in [(ToolAnchor.bottom, StatusBar.Tool.tests), (.bottom, .find), (.right, .agents)] {
            let dock = ToolDock(anchor: anchor)
            var hidden = 0
            dock.onHide = { hidden += 1 }
            dock.show(tool, view: NSView())
            let buttons = all(FolioIconButton.self, in: dock).filter { !$0.isHiddenOrHasHiddenAncestor }
            XCTAssertEqual(buttons.map(\.toolTip), ["Hide (⇧⎋)"])
            buttons.first?.performClick(nil)
            XCTAssertEqual(hidden, 1)
        }
    }

    func testFindSaysWhatItHas() {
        let find = ResultsPanel(frame: NSRect(x: 0, y: 0, width: 900, height: 260))
        find.prepareFind(root: "/p", query: "")
        XCTAssertEqual(find.emptyForTesting.title, "Search the project")
        find.prepareFind(root: "/p", query: "total")
        find.set(results: [])
        XCTAssertEqual(find.emptyForTesting.title, "No results for “total”")
        let line = ResultLine(path: "/p/a.php", line: 0, column: 0, length: 5, text: "total")
        find.set(results: [line, line])
        XCTAssertTrue(find.emptyForTesting.isHidden)
        XCTAssertEqual(find.statusForTesting, "2 results in 1 file")
        find.show(title: "", root: "/p", results: [], empty: "No problems in the open files")
        XCTAssertEqual(find.emptyForTesting.title, "No problems in the open files")
    }

    func testTestButtonsFollowTheRun() {
        let p = TestResultsPanel(frame: NSRect(x: 0, y: 0, width: 900, height: 260))
        XCTAssertFalse(p.emptyForTesting.isHidden)
        XCTAssertTrue(p.enabledForTesting == (false, false, false))
        p.begin(command: "phpunit", root: "/p")
        XCTAssertTrue(p.emptyForTesting.isHidden)
        XCTAssertTrue(p.enabledForTesting == (false, false, true))
        let bad = TestNode(name: "testDiscount"); bad.status = .failed
        p.finish(roots: [bad], exitCode: 1, elapsed: 1)
        XCTAssertTrue(p.enabledForTesting == (true, true, false))
        p.begin(command: "phpunit", root: "/p")
        p.finish(roots: [TestNode(name: "testSum")], exitCode: 0, elapsed: 1)
        XCTAssertTrue(p.enabledForTesting == (true, false, false))
    }

    func testSnapshots() {
        for dark in [false, true] {
            RoastTestTheme.with(dark: dark, roast: true) {
                @MainActor func shoot(_ tool: StatusBar.Tool, _ view: NSView, _ name: String) {
                    let dock = ToolDock(anchor: .bottom)
                    dock.fill = { $0.editor }
                    dock.show(tool, view: view)
                    let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
                    w.isReleasedWhenClosed = false
                    w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    w.contentView = dock
                    dock.layoutSubtreeIfNeeded()
                    ViewSnapshot.write(dock, size: NSSize(width: 900, height: 300), dark: dark, name: "tools-\(name)-\(dark ? "dark" : "light")")
                    w.close()
                }
                shoot(.tests, TestResultsPanel(frame: .zero), "tests-empty")
                let done = TestResultsPanel(frame: .zero)
                let suite = TestNode(name: "CartTest"); suite.isSuiteFlag = true
                let bad = TestNode(name: "testDiscount"); bad.status = .failed; bad.message = "Failed asserting that 9 matches 10"
                suite.children = [TestNode(name: "testSum"), bad]
                done.begin(command: "vendor/bin/phpunit", root: "/p")
                done.finish(roots: [suite], exitCode: 1, elapsed: 1.2)
                shoot(.tests, done, "tests")
                let find = ResultsPanel(frame: .zero)
                find.prepareFind(root: "/p", query: "")
                shoot(.find, find, "find-empty")
                let found = ResultsPanel(frame: .zero)
                found.prepareFind(root: "/p", query: "total")
                found.set(results: [ResultLine(path: "/p/src/Cart.php", line: 11, column: 8, length: 6, text: "        $total = $this->sum();")])
                shoot(.find, found, "find")
                let problems = ResultsPanel(frame: .zero)
                problems.show(title: "1 problem in open files", root: "/p", results: [
                    ResultLine(path: "/p/src/Cart.php", line: 11, column: 8, length: 0, text: "Undefined variable $totl", mark: UI.Status.danger)])
                shoot(.problems, problems, "problems")
            }
        }
    }
}
