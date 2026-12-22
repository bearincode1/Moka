import XCTest
import AppKit
import MokaCore
@testable import MokaGitUI

@MainActor final class DiffThemeTests: XCTestCase {
    func testScrollPositionSurvivesThemeChange() {
        _ = NSApplication.shared
        let text = (0..<400).map { "line \($0)" }.joined(separator: "\n")
        let v = FileDiffView(title: "t", leftTitle: "l", left: text, rightTitle: "r", right: text + "\nx", language: .plain, settings: AppSettings())
        v.showsWholeFile = true
        defer { v.showsWholeFile = false }   // remembered for new viewers
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled], backing: .buffered, defer: true)
        w.isReleasedWhenClosed = false
        w.contentView = v
        defer { w.close() }
        v.layoutSubtreeIfNeeded()
        v.leftScroll.contentView.scroll(to: NSPoint(x: 0, y: 900))
        v.leftScroll.reflectScrolledClipView(v.leftScroll.contentView)
        let saved = ThemeRegistry.shared.userThemes
        defer { ThemeRegistry.shared.userThemes = saved }
        ThemeRegistry.shared.userThemes = [Theme(id: "scrolltest", name: "S", isDark: false)]   // posts didChange
        XCTAssertEqual(v.leftScroll.contentView.bounds.origin.y, 900, accuracy: 0.5)
        v.themeDidChange()   // same generation: skipped
        XCTAssertEqual(v.leftScroll.contentView.bounds.origin.y, 900, accuracy: 0.5)
    }

    func testRevealMarksTheOneBasedLineOfTheNewVersion() {
        let view = FileDiffView(title: "a.swift", leftTitle: "Base", left: "a\nb\nc\n", rightTitle: "Head", right: "a\nX\nc\n",
                                language: .plain, settings: AppSettings(), showsToolbar: false)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 400)
        view.layoutSubtreeIfNeeded()
        for mode in [FileDiffView.Mode.sideBySide, .unified] {
            view.mode = mode
            view.layoutSubtreeIfNeeded()
            XCTAssertTrue(view.reveal(newLine: 2))
            let tv = mode == .unified ? view.leftView : view.rightView
            XCTAssertEqual(tv.lineAtCaret, "X", "\(mode)")
            XCTAssertEqual(tv.selectedRange().length, 0, "a selection would cover the colours of the change")
            let gutter = mode == .unified ? view.leftGutter : view.rightGutter
            XCTAssertEqual(gutter.markedRow, tv.content.row(containing: tv.selectedRange().location))
            XCTAssertEqual(view.selectedHeadLine, 2, "it takes a comment")
            XCTAssertFalse(view.reveal(newLine: 99))
        }
    }
}

extension NSTextView {
    /// The text of the line the caret is on.
    var lineAtCaret: String {
        let text = string as NSString
        return text.substring(with: text.lineRange(for: selectedRange())).trimmingCharacters(in: .newlines)
    }
}
