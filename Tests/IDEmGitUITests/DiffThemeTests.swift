import XCTest
import AppKit
import IDEmCore
@testable import IDEmGitUI

@MainActor final class DiffThemeTests: XCTestCase {
    func testScrollPositionSurvivesThemeChange() {
        _ = NSApplication.shared
        let text = (0..<400).map { "line \($0)" }.joined(separator: "\n")
        let v = FileDiffView(title: "t", leftTitle: "l", left: text, rightTitle: "r", right: text + "\nx", language: .plain, settings: AppSettings())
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
}
