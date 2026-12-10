import XCTest
import AppKit
import MokaCore
@testable import MokaGitUI

@MainActor final class FileDiffViewTests: XCTestCase {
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
}
