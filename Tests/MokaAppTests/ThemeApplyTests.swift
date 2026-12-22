import XCTest
import AppKit
@testable import MokaApp
@testable import MokaCore
@testable import MokaEditor
import MokaSyntax

@MainActor
final class ThemeApplyTests: XCTestCase {
    private func window(_ content: NSView) -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled, .closable],
                         backing: .buffered, defer: true)
        w.contentView = content
        w.isReleasedWhenClosed = false
        return w
    }

    func testReapplyReachesEveryWindow() throws {
        let shared = ThemeRegistry.shared
        let savedUsers = shared.userThemes
        defer { shared.userThemes = savedUsers; ThemeApplier.reapplyAll() }

        // Window 1: a project-style window with a nested editor and a plain nested view
        let editor = CodeEditorView(language: .plain, settings: AppSettings())
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let f = NSRect(x: 0, y: 0, width: 50, height: 50)
        let nested = NSView(frame: f), deep = NSView(frame: f)
        nested.addSubview(deep)
        container.addSubview(nested); container.addSubview(editor)
        let w1 = window(container)

        // Window 2: a different window with a ThemedView and a nested plain view
        let themed = ThemedView()
        let inner = NSView(frame: f)
        themed.addSubview(inner)
        let w2 = window(themed)

        // Window 3: a detached window that is never shown
        let w3Content = NSView()
        let w3Inner = NSView(frame: f); w3Content.addSubview(w3Inner)
        let w3 = window(w3Content)

        for w in [w1, w2, w3] { w.orderFront(nil) }
        defer { for w in [w1, w2, w3] { w.close() } }
        XCTAssertTrue(NSApp.windows.contains(w1) && NSApp.windows.contains(w2) && NSApp.windows.contains(w3))

        for v in [container, nested, deep, themed, inner, w3Content, w3Inner] as [NSView] { v.needsDisplay = false }

        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let activeID = shared.resolvedTheme(dark: dark).id
        shared.userThemes = [Theme(id: activeID, name: "Override", isDark: dark,
                                   editor: ["background": "#123456", "foreground": "#FEDCBA"])]
        // `userThemes` invalidation alone must not be what reaches the plain nested views
        for v in [nested, deep, inner, w3Inner] as [NSView] { v.needsDisplay = false }
        ThemeApplier.reapplyAll()

        XCTAssertEqual(ThemeColor.hex(editor.currentTheme.background), "#123456")
        for (name, v) in [("nested", nested), ("deep", deep), ("themed", themed), ("inner", inner),
                          ("w3Content", w3Content), ("w3Inner", w3Inner)] as [(String, NSView)] {
            XCTAssertTrue(v.needsDisplay, "\(name) was not redrawn")
        }
    }

    func testOneThemeChangeAppliesOncePerEditor() {
        let shared = ThemeRegistry.shared
        let saved = shared.userThemes
        defer { shared.userThemes = saved }
        let editor = CodeEditorView(language: .plain, settings: AppSettings())
        let w = window(editor); w.orderFront(nil)
        defer { w.close() }
        let before = editor.themeApplyCount
        shared.userThemes = [Theme(id: "once", name: "Once", isDark: false)]
        ThemeApplier.reapplyAll()
        XCTAssertEqual(editor.themeApplyCount, before + 1)
    }

    private final class Rows: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var made: [Int] = []
        func numberOfRows(in tableView: NSTableView) -> Int { 5 }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            made.append(row)
            return NSTextField(labelWithString: "\(row)")
        }
    }

    /// Rows are built with the colours of the moment, so a change of theme builds them again; what is selected stays.
    func testListsBuildTheirRowsAgain() {
        let table = NSTableView(), rows = Rows()
        table.addTableColumn(NSTableColumn(identifier: .init("c")))
        table.dataSource = rows
        table.delegate = rows
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        scroll.documentView = table
        let w = window(scroll)
        w.orderFront(nil)
        defer { w.close() }
        table.reloadData()
        table.layoutSubtreeIfNeeded()
        table.selectRowIndexes([2], byExtendingSelection: false)
        XCTAssertEqual(Set(rows.made), Set(0..<5))
        rows.made = []
        ThemeApplier.reapplyAll()
        table.layoutSubtreeIfNeeded()
        XCTAssertEqual(rows.made.sorted(), Array(0..<5))
        XCTAssertEqual(table.selectedRow, 2)
    }
}
