import XCTest
import AppKit
@testable import MokaApp
import MokaCore

/// Replace in Project in its panel: nothing is written that was not seen and left ticked.
@MainActor
final class ReplacePanelTests: XCTestCase {
    private func line(_ file: String, _ n: Int, _ text: String, _ match: String) -> ResultLine {
        let r = (text as NSString).range(of: match)
        return ResultLine(path: "/p/" + file, line: n, column: r.location, length: r.length, text: text)
    }
    private func panel() -> (ResultsPanel, () -> [ProjectReplace.Change]) {
        let p = ResultsPanel(frame: NSRect(x: 0, y: 0, width: 900, height: 260))
        var sent: [ProjectReplace.Change] = []
        p.onReplace = { sent = $0 }
        p.prepareFind(root: "/p", query: "old", replacing: true)
        return (p, { sent })
    }

    func testOnlyWhatIsTickedIsReplaced() {
        let (p, sent) = panel()
        XCTAssertFalse(p.canReplaceForTesting, "still searching")
        p.set(results: [line("a.php", 0, "old one", "old"), line("a.php", 4, "  the old", "old"), line("b.php", 2, "old", "old")])
        XCTAssertEqual(p.replaceTitleForTesting, "Remove 3", "with nothing to put instead it says so")
        p.typeReplacementForTesting("new")
        XCTAssertEqual(p.replaceTitleForTesting, "Replace 3")
        XCTAssertEqual(p.rowsForTesting, ["☑ a.php   2", "☑ 1   oldnew one", "☑ 5   the oldnew", "☑ b.php   1", "☑ 3   oldnew"])
        p.tickForTesting(row: 1)
        XCTAssertEqual(p.rowsForTesting.prefix(3), ["⊟ a.php   2", "☐ 1   old one", "☑ 5   the oldnew"])
        p.tickForTesting(row: 3)
        XCTAssertEqual(p.replaceTitleForTesting, "Replace 1")
        p.tickForTesting(row: 0)
        XCTAssertEqual(p.replaceTitleForTesting, "Replace 2", "a file with some ticked takes them all")
        p.tickForTesting(row: 0)
        XCTAssertFalse(p.canReplaceForTesting)
        p.tickForTesting(row: 2)
        p.replaceForTesting()
        XCTAssertEqual(sent().map { "\($0.match.path):\($0.match.line) \($0.newText)" }, ["/p/a.php:4 new"])
        XCTAssertFalse(p.canReplaceForTesting, "once")
    }

    func testTheListMustBeOfWhatIsTyped() {
        let (p, _) = panel()
        p.set(results: [line("a.php", 0, "old one", "old")])
        p.typeReplacementForTesting("new")
        XCTAssertTrue(p.canReplaceForTesting)
        p.typeQueryForTesting("older")
        XCTAssertFalse(p.canReplaceForTesting, "the list is still the one for “old”")
        p.typeQueryForTesting("old")
        XCTAssertTrue(p.canReplaceForTesting)
        p.show(title: "Usages of old", root: "/p", results: [line("a.php", 0, "old one", "old")])
        XCTAssertFalse(p.canReplaceForTesting)
        XCTAssertEqual(p.rowsForTesting, ["a.php   1", "1   old one"], "a list of usages is only a list")
    }

    /// ⇧⌘R over a list that is not this search's, whole and of now: it searches again before anything can be written.
    func testReplacingNeverStartsFromAnotherList() {
        let p = ResultsPanel(frame: NSRect(x: 0, y: 0, width: 900, height: 260))
        var asked: [String] = []
        p.onSearch = { q, _, _ in asked.append(q) }
        p.prepareFind(root: "/p", query: "old")
        p.set(results: [line("a.php", 0, "old one", "old")])
        p.prepareFind(root: "/p", query: "", replacing: true)
        XCTAssertEqual(asked, ["old", "old"], "finding stops at some lines of each file")
        p.typeReplacementForTesting("new")
        XCTAssertFalse(p.canReplaceForTesting)

        p.set(results: [line("a.php", 0, "old one", "old")])
        XCTAssertTrue(p.canReplaceForTesting)
        p.show(title: "Usages of bar", root: "/p", results: [line("a.php", 7, "bar()", "bar")])
        p.prepareFind(root: "/p", query: "", replacing: true)
        XCTAssertEqual(asked.count, 3)
        XCTAssertFalse(p.canReplaceForTesting)
        XCTAssertEqual(p.rowsForTesting, [], "the usages are not matches of “old”")

        p.set(results: [line("a.php", 0, "old one", "old")])
        p.typeQueryForTesting("")
        p.prepareFind(root: "/p", query: "", replacing: true)
        p.typeQueryForTesting("old")
        XCTAssertFalse(p.canReplaceForTesting, "with nothing to look for the list goes")
        XCTAssertEqual(p.rowsForTesting, [])
    }

    func testReplacingBeforeAnySearch() {
        let p = ResultsPanel(frame: NSRect(x: 0, y: 0, width: 900, height: 260))
        p.show(title: "To Do", root: "/p", results: [line("a.php", 7, "// TODO x", "TODO")])
        p.prepareFind(root: "/p", query: "", replacing: true)
        p.typeReplacementForTesting("new")
        XCTAssertEqual(p.rowsForTesting, [])
        XCTAssertFalse(p.canReplaceForTesting)
        p.set(results: [line("a.php", 0, "old one", "old")])   // whatever lands there, nothing says what was looked for
        p.typeReplacementForTesting("newer")
        XCTAssertEqual(p.rowsForTesting, ["– a.php   1", "– 1   old one"])
        XCTAssertFalse(p.canReplaceForTesting)
    }

    func testAnotherWorktreeStartsWithoutTheList() {
        let (p, _) = panel()
        p.set(results: [line("a.php", 0, "old one", "old")])
        p.typeReplacementForTesting("new")
        p.worktreeChanged(to: "/q")
        XCTAssertEqual(p.rowsForTesting, [])
        XCTAssertFalse(p.canReplaceForTesting)
        XCTAssertEqual(p.statusForTesting, "")
        p.show(title: "To Do", root: "/q", results: [line("a.php", 7, "// TODO x", "TODO")])
        p.worktreeChanged(to: "/p")
        XCTAssertEqual(p.rowsForTesting.count, 2, "a list with a title says what it is of")
    }

    func testAMatchTheExpressionDoesNotGiveCannotBeTicked() {
        let p = ResultsPanel(frame: NSRect(x: 0, y: 0, width: 900, height: 260))
        p.regexForTesting = true
        p.prepareFind(root: "/p", query: "(o)ld", replacing: true)
        p.typeReplacementForTesting("$1K")
        var other = line("a.php", 1, "xx old", "old"); other.length = 2
        p.set(results: [line("a.php", 0, "old one", "old"), other])
        XCTAssertEqual(p.rowsForTesting, ["☑ a.php   2", "☑ 1   oldoK one", "– 2   xx old"])
        XCTAssertEqual(p.replaceTitleForTesting, "Replace 1")
    }

    func testSnapshots() {
        for dark in [false, true] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let (p, _) = panel()
                p.set(results: [line("src/Billing/Invoice.php", 11, "        $invoice = Invoice::draft($order);", "Invoice::draft"),
                                line("src/Billing/Invoice.php", 40, "        return Invoice::draft($copy)->total();", "Invoice::draft"),
                                line("tests/InvoiceTest.php", 7, "        $this->assertNotNull(Invoice::draft($order));", "Invoice::draft")])
                p.typeQueryForTesting("old"); p.typeReplacementForTesting("Invoice::open")
                p.tickForTesting(row: 2)
                let dock = ToolDock(anchor: .bottom)
                dock.fill = { $0.editor }
                dock.show(.find, view: p)
                let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
                w.isReleasedWhenClosed = false
                w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                w.contentView = dock
                dock.layoutSubtreeIfNeeded()
                ViewSnapshot.write(dock, size: NSSize(width: 900, height: 300), dark: dark, name: "replace-\(dark ? "dark" : "light")")
                w.close()
            }
        }
    }

    /// Writing many files takes a while, and the user may be looking at something else by the time it ends.
    func testAnEndThatComesAfterAnotherSearch() {
        let (p, sent) = panel()
        var asked: [String] = []
        p.onSearch = { q, _, _ in asked.append(q) }
        p.set(results: [line("a.php", 0, "old one", "old"), line("b.php", 0, "old two", "old")])
        p.typeReplacementForTesting("new")
        p.tickForTesting(row: 0)
        p.replaceForTesting()
        p.typeReplacementForTesting("newer")
        p.tickForTesting(row: 3)
        XCTAssertFalse(p.canReplaceForTesting)
        p.replaced(1, leftAlone: [], records: [])
        XCTAssertEqual(p.rowsForTesting, ["☑ a.php   1", "☑ 1   oldnewer one"], "what was sent goes, whatever is ticked by then")
        XCTAssertEqual(sent().map(\.match.path), ["/p/b.php"])

        p.set(results: [line("a.php", 0, "old one", "old")])
        p.replaceForTesting()
        p.prepareFind(root: "/p", query: "other", replacing: true)
        XCTAssertEqual(asked, [], "it would read some files as they were and some as they are now")
        XCTAssertEqual(p.statusForTesting, "Searching…")
        XCTAssertFalse(p.canReplaceForTesting, "one at a time")
        p.typeQueryForTesting("others")
        p.replaced(1, leftAlone: [], records: [.init(path: "/p/a.php", before: Data(), after: Data())])
        XCTAssertEqual(asked, ["other"])
        p.typeQueryForTesting("other")
        XCTAssertFalse(p.canReplaceForTesting)
        p.set(results: [line("c.php", 0, "other", "other")])
        XCTAssertEqual(p.rowsForTesting.count, 2)
        XCTAssertEqual(p.statusForTesting, "1 result in 1 file")
        XCTAssertTrue(p.canReplaceForTesting)
        p.replaceForTesting()
        p.worktreeChanged(to: "/q")
        p.replaced(1, leftAlone: [], records: [])
        XCTAssertEqual(p.statusForTesting, "", "of the other worktree")
        XCTAssertEqual(asked.count, 1)
    }
}
