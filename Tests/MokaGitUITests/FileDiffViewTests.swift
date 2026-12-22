import XCTest
import AppKit
import MokaCore
@testable import MokaGitUI

@MainActor final class FileDiffViewTests: XCTestCase {
    /// The viewer's choices are remembered for new viewers: each test starts from the defaults.
    override func setUp() async throws {
        for key in ["Moka.diffShowsWholeFile", "Moka.diffIgnoresWhitespace"] { UserDefaults.standard.removeObject(forKey: key) }
    }
    override func tearDown() async throws { try await setUp() }

    private func view(mode: FileDiffView.Mode) -> FileDiffView {
        _ = NSApplication.shared
        let v = FileDiffView(title: "t", leftTitle: "l", left: "a\nb\nc\n", rightTitle: "r", right: "a\nB\nc\nd\n",
                             language: .plain, settings: AppSettings(), showsToolbar: false)
        v.mode = mode
        return v
    }

    func testUnifiedRowsMapToOneBasedHeadLines() {
        let v = view(mode: .unified)
        // a, -b, +B, c, +d
        XCTAssertEqual(v.headLine(atRow: 0), 1)
        XCTAssertNil(v.headLine(atRow: 1), "a deleted row has no head line")
        XCTAssertEqual(v.headLine(atRow: 2), 2)
        XCTAssertEqual(v.headLine(atRow: 3), 3)
        XCTAssertEqual(v.headLine(atRow: 4), 4)
        XCTAssertNil(v.headLine(atRow: 99))
    }

    func testSideBySideRowsMapToOneBasedHeadLines() {
        let v = view(mode: .sideBySide)
        XCTAssertEqual(v.headLine(atRow: 0), 1)
        XCTAssertEqual(v.headLine(atRow: 1), 2, "the changed row's head side is line 2")
        XCTAssertEqual(v.headLine(atRow: 2), 3)
        XCTAssertEqual(v.headLine(atRow: 3), 4)
    }

    func testSideBySideFillerRowIsNotCommentable() {
        _ = NSApplication.shared
        let v = FileDiffView(title: "t", leftTitle: "l", left: "a\nb\nc\n", rightTitle: "r", right: "a\nc\n",
                             language: .plain, settings: AppSettings(), showsToolbar: false)
        v.mode = .sideBySide
        XCTAssertEqual(v.headLine(atRow: 0), 1)
        XCTAssertNil(v.headLine(atRow: 1), "the deleted line is a filler on the head side")
        XCTAssertEqual(v.headLine(atRow: 2), 2)
    }

    func testSelectedHeadLineFollowsTheCaretOnTheHeadSide() {
        for mode in [FileDiffView.Mode.unified, .sideBySide] {
            let v = view(mode: mode)
            let tv = mode == .unified ? v.leftView : v.rightView
            var seen: [Int?] = []
            v.onHeadLineSelected = { seen.append($0) }
            let starts = tv.lineStarts
            tv.setSelectedRange(NSRange(location: starts[mode == .unified ? 3 : 2], length: 0))
            XCTAssertEqual(v.selectedHeadLine, 3, "\(mode)")
            XCTAssertEqual(seen.last ?? nil, 3, "\(mode)")
            if mode == .unified {
                tv.setSelectedRange(NSRange(location: starts[1], length: 0))
                XCTAssertNil(v.selectedHeadLine, "a deleted row cannot take a comment")
            }
        }
    }

    func testBaseSideSelectionIsNotCommentable() {
        let v = view(mode: .sideBySide)
        v.leftView.setSelectedRange(NSRange(location: v.leftView.lineStarts[1], length: 0))
        XCTAssertNil(v.selectedHeadLine)
    }

    /// 60 lines with the given ones (one-based) changed on the new side.
    private func long(_ changed: Set<Int>, lines: Int = 60) -> (old: String, new: String) {
        let old = (1...lines).map { "line \($0)" }
        return (old.joined(separator: "\n") + "\n",
                old.enumerated().map { changed.contains($0.offset + 1) ? "\($0.element) changed" : $0.element }.joined(separator: "\n") + "\n")
    }

    private func laidOut(_ sides: (old: String, new: String), mode: FileDiffView.Mode) -> FileDiffView {
        _ = NSApplication.shared
        let v = FileDiffView(title: "t", leftTitle: "l", left: sides.old, rightTitle: "r", right: sides.new,
                             language: .plain, settings: AppSettings(), showsToolbar: false)
        v.mode = mode
        v.frame = NSRect(x: 0, y: 0, width: 800, height: 300)
        v.layoutSubtreeIfNeeded()
        return v
    }

    func testNextAndPreviousContinueFromARevealedLine() {
        for mode in [FileDiffView.Mode.sideBySide, .unified] {
            let v = laidOut(long([5, 20, 40, 55]), mode: mode)
            XCTAssertTrue(v.reveal(newLine: 40))
            XCTAssertEqual(v.status, "Change 3 of 4", "\(mode): the revealed line is in the third change")
            v.nextChange()
            XCTAssertEqual(v.status, "Change 4 of 4", "\(mode)")

            // A line between two changes: next and previous are the ones around it.
            XCTAssertTrue(v.reveal(newLine: 30))
            v.nextChange()
            XCTAssertEqual(v.status, "Change 3 of 4", "\(mode)")
            XCTAssertTrue(v.reveal(newLine: 30))
            v.previousChange()
            XCTAssertEqual(v.status, "Change 2 of 4", "\(mode)")

            // Past the last change, a host with more files is asked for the next one.
            var past: [Bool] = []
            v.onNavigatePastEnd = { past.append($0) }
            XCTAssertTrue(v.reveal(newLine: 58))
            v.nextChange()
            XCTAssertTrue(v.reveal(newLine: 2))
            v.previousChange()
            XCTAssertEqual(past, [true, false], "\(mode)")
        }
    }

    func testANewVersionOfTheSameFileKeepsTheReadersPlace() {
        let v = laidOut(long([5, 200, 380], lines: 400), mode: .sideBySide)
        v.showsWholeFile = true
        v.nextChange()
        XCTAssertEqual(v.status, "Change 2 of 3")
        let y = v.leftScroll.contentView.bounds.origin.y
        XCTAssertGreaterThan(y, 0)
        let sides = long([5, 200, 210, 380], lines: 400)
        v.show(title: "t", leftTitle: "l", left: sides.old, rightTitle: "r", right: sides.new, language: .plain, keepingPosition: true)
        XCTAssertEqual(v.leftScroll.contentView.bounds.origin.y, y, accuracy: 1)
        XCTAssertEqual(v.status, "Change 2 of 4")

        // Lines added above move the text down; what the reader looks at stays put.
        let added = String(repeating: "added\n", count: 30) + sides.new
        v.show(title: "t", leftTitle: "l", left: sides.old, rightTitle: "r", right: added, language: .plain, keepingPosition: true)
        XCTAssertGreaterThan(v.leftScroll.contentView.bounds.origin.y, y + 200)

        v.show(title: "other", leftTitle: "l", left: sides.old, rightTitle: "r", right: sides.new, language: .plain)
        XCTAssertEqual(v.status, "Change 1 of 4", "another file starts at its first change")
    }

    // MARK: Folds

    func testLongUnchangedPartsAreFoldedUntilTheReaderOpensThem() {
        for mode in [FileDiffView.Mode.sideBySide, .unified] {
            let v = laidOut(long([50], lines: 100), mode: mode)
            XCTAssertTrue(v.leftView.string.hasPrefix("46 unchanged lines\nline 47\n"), "\(mode): \(v.leftView.string.prefix(60))")
            XCTAssertEqual(v.status, "Change 1 of 1")
            XCTAssertNil(v.headLine(atRow: 0))

            v.leftView.onOpenFold?(0)
            XCTAssertTrue(v.leftView.string.hasPrefix("line 1\nline 2\n"), "\(mode)")
            XCTAssertTrue(v.leftView.string.hasSuffix("line 53\n47 unchanged lines\n"), "\(mode): the other fold stays")
            XCTAssertEqual(v.status, "Change 1 of 1", "the reader is still at the same change")

            // Another file starts folded again; a new version of this one keeps what was opened.
            let sides = long([50], lines: 100)
            v.show(title: "t", leftTitle: "l", left: sides.old, rightTitle: "r", right: sides.new, language: .plain, keepingPosition: true)
            XCTAssertTrue(v.leftView.string.hasPrefix("line 1\n"))
            v.show(title: "u", leftTitle: "l", left: sides.old, rightTitle: "r", right: sides.new, language: .plain)
            XCTAssertTrue(v.leftView.string.hasPrefix("46 unchanged lines\n"))

            v.showsWholeFile = true
            XCTAssertFalse(v.leftView.string.contains("unchanged lines"))
            v.showsWholeFile = false
        }
    }

    func testRevealOpensTheFoldTheLineIsIn() {
        for mode in [FileDiffView.Mode.sideBySide, .unified] {
            let v = laidOut(long([50], lines: 100), mode: mode)
            XCTAssertTrue(v.reveal(newLine: 90))
            let head = mode == .unified ? v.leftView : v.rightView
            XCTAssertEqual(head.lineAtCaret, "line 90")
            XCTAssertTrue(v.leftView.string.hasPrefix("46 unchanged lines\n"), "only that one")
            let top = v.leftScroll.contentView.bounds.minY, row = head.content.row(containing: head.selectedRange().location)
            XCTAssertTrue((top...top + v.leftScroll.contentView.bounds.height).contains(head.content.top(of: row)), "it is on screen")
        }
    }

    // MARK: What the lines cannot show

    func testAMissingLastNewlineAndConvertedLineEndingsAreShown() {
        _ = NSApplication.shared
        let v = laidOut(("a\nb\n", "a\nb"), mode: .unified)
        XCTAssertEqual(v.changeCount, 1)
        XCTAssertEqual(v.leftView.content.lines.compactMap(\.note), ["No newline at end of file"])
        v.show(title: "t", leftTitle: "Base", left: "a\r\nb\r\n", rightTitle: "Head", right: "a\nb\n", language: .plain)
        XCTAssertEqual(v.status, "Only line endings differ (CRLF → LF)")
        XCTAssertEqual(v.titlesForTesting.first, "Base · CRLF  →  Head · LF")
    }

    func testIgnoringWhitespace() {
        let v = laidOut(("a\n\tb\nc\n", "a\n    b\nC\n"), mode: .sideBySide)
        XCTAssertEqual(v.changeCount, 1)
        v.ignoresWhitespace = true
        XCTAssertEqual(v.leftView.content.lines.map(\.kind), [.same, .same, .removed])
        XCTAssertTrue(laidOut(("a", "b"), mode: .sideBySide).ignoresWhitespace, "new viewers open the same way")
    }

    /// A comment opened in removed text must not colour the lines after it as a comment.
    func testEachVersionIsHighlightedByItself() throws {
        _ = NSApplication.shared
        let v = FileDiffView(title: "t", leftTitle: "l", left: "/* old\n*/\nlet a = 1\n", rightTitle: "r", right: "let b = 2\nlet a = 1\n",
                             language: .swift, settings: AppSettings(), showsToolbar: false)
        v.mode = .unified
        let text = try XCTUnwrap(v.leftView.textStorage)
        func colour(of s: String) -> NSColor? { text.attribute(.foregroundColor, at: (text.string as NSString).range(of: s).location, effectiveRange: nil) as? NSColor }
        XCTAssertNotNil(colour(of: "let b"))
        XCTAssertEqual(colour(of: "let a"), colour(of: "let b"), "both are the keyword")
        XCTAssertNotEqual(colour(of: "let a"), colour(of: "/* old"))
    }

    // MARK: Long files

    /// Long enough to be compared away from the main thread.
    private func huge(_ mark: String) -> (old: String, new: String) {
        let old = (0..<9000).map { "let value\($0) = \"\(mark)\"" }
        var new = old
        new[4000] = "let value4000 = 1"
        return (old.joined(separator: "\n") + "\n", new.joined(separator: "\n") + "\n")
    }

    func testALongFileArrivesLaterAndAnOlderOneNeverReplacesIt() async {
        let v = laidOut(("a\n", "b\n"), mode: .sideBySide)
        let first = huge("first"), second = huge("second")
        var statuses: [String] = []
        v.onStatusChange = { statuses.append($0) }
        v.show(title: "1", leftTitle: "l", left: first.old, rightTitle: "r", right: first.new, language: .swift)
        XCTAssertEqual(v.status, "Comparing…")
        XCTAssertEqual(v.leftView.string, "", "the file before is gone at once")
        XCTAssertEqual(v.changeCount, 0)
        v.nextChange()   // nothing to step through yet
        v.show(title: "2", leftTitle: "l", left: second.old, rightTitle: "r", right: second.new, language: .swift)
        await v.settleForTesting()
        XCTAssertEqual(v.status, "Change 1 of 1")
        XCTAssertTrue(v.leftView.string.contains("second"))
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(v.leftView.string.contains("first"))
        XCTAssertEqual(statuses.filter { $0.hasPrefix("Change") }, ["Change 1 of 1"])

        // Known by now: shown at once.
        v.show(title: "2", leftTitle: "l", left: second.old, rightTitle: "r", right: second.new, language: .swift)
        XCTAssertEqual(v.status, "Change 1 of 1")
    }

    func testALineAskedForWhileALongFileIsComparedIsShownWhenItArrives() async {
        let v = laidOut(("a\n", "b\n"), mode: .unified)
        let sides = huge("reveal")
        v.show(title: "1", leftTitle: "l", left: sides.old, rightTitle: "r", right: sides.new, language: .swift)
        XCTAssertFalse(v.reveal(newLine: 20_000))
        XCTAssertTrue(v.reveal(newLine: 100))
        await v.settleForTesting()
        XCTAssertEqual(v.leftView.lineAtCaret, "let value99 = \"reveal\"")
    }

    // MARK: Header

    func testTheHeaderShowsTheFileAndTheChange() throws {
        _ = NSApplication.shared
        let sides = long([5, 40])
        let v = FileDiffView(title: "Sources/App/a.swift", leftTitle: "l", left: sides.old, rightTitle: "r", right: sides.new,
                             language: .swift, settings: AppSettings())
        v.frame = NSRect(x: 0, y: 0, width: 900, height: 300)
        v.layoutSubtreeIfNeeded()
        let header = try XCTUnwrap(v.header)
        func text(_ id: String) -> String? {
            func find(_ view: NSView) -> NSTextField? {
                (view as? NSTextField).flatMap { $0.accessibilityIdentifier() == id ? $0 : nil } ?? view.subviews.lazy.compactMap(find).first
            }
            return find(header)?.stringValue
        }
        XCTAssertEqual(text("diff-file"), "Sources/App/a.swift")
        XCTAssertEqual(text("diff-count"), "Change 1 of 2")
        XCTAssertEqual([header.previous, header.next, header.options, header.open].map(\.toolTip),
                       ["Previous Change (⇧F7)", "Next Change (F7)", "Diff Options", "Open in Editor"])
        XCTAssertEqual(header.mode.titles, ["Side by Side", "Unified"])
        XCTAssertEqual(header.optionsMenu().items.map(\.title), ["Ignore Whitespace", "Show Unchanged Lines"])

        header.next.performClick(nil)
        XCTAssertEqual(text("diff-count"), "Change 2 of 2")
        v.mode = .unified
        XCTAssertEqual(header.mode.selectedSegment, 1)
        header.mode.select(0)
        XCTAssertEqual(v.mode, .sideBySide)

        XCTAssertTrue(header.open.isHidden, "nothing to open it with")
        var opened: [Int] = []
        v.onOpenInEditor = { opened.append($0) }
        XCTAssertFalse(header.open.isHidden)
        header.open.performClick(nil)
        XCTAssertEqual(opened, [40], "at the change on show")
        v.rightView.setSelectedRange(NSRange(location: v.rightView.lineStarts[1], length: 0))
        header.open.performClick(nil)
        XCTAssertEqual(opened, [40, v.selectedHeadLine ?? 0], "or at the line the reader clicked since")
        v.previousChange()
        header.open.performClick(nil)
        XCTAssertEqual(opened.last, 5)

        v.showMessage("Binary file.", title: "logo.png")
        XCTAssertEqual(text("diff-file"), "logo.png")
        XCTAssertEqual(v.messageForTesting, "Binary file.")
        XCTAssertFalse(header.open.isEnabled)
        v.show(title: "gone.txt", leftTitle: "l", left: "a\n", rightTitle: "r", right: "", language: .plain)
        XCTAssertNil(v.messageForTesting)
        XCTAssertFalse(header.open.isEnabled, "a deleted file has nothing to open")
    }

    func testAChangedEditorFontRedrawsInPlace() {
        let v = laidOut(long([5, 40, 55]), mode: .sideBySide)
        v.nextChange()
        var settings = AppSettings()
        settings.fontSize = 19
        v.settings = settings
        let fold = (v.leftView.string as NSString).range(of: "unchanged lines").location
        XCTAssertEqual((v.leftView.textStorage?.attribute(.font, at: fold, effectiveRange: nil) as? NSFont)?.pointSize, 17)
        let line = (v.leftView.string as NSString).range(of: "line 5").location
        XCTAssertEqual((v.leftView.textStorage?.attribute(.font, at: line, effectiveRange: nil) as? NSFont)?.pointSize, 19)
        XCTAssertEqual(v.status, "Change 2 of 3")
    }
}
