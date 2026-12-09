import XCTest
import AppKit
import SwiftUI
import MokaCore
@testable import MokaApp

/// The palette, task editor and welcome window under the Roast themes and today's.
@MainActor
final class DialogsRoastTests: XCTestCase {
    // MARK: Palette

    private func palette(_ log: Log? = nil) -> PaletteController {
        let p = PaletteController()
        let items = ["AppDelegate.swift", "Palette.swift", "Package.swift"].map { name in
            PaletteItem(title: name, subtitle: "Sources/MokaApp", icon: "doc") { log?.activated.append(name) }
        }
        p.setItemsForTesting(items)
        return p
    }
    final class Log { var activated: [String] = [] }

    func testPaletteRoastBackdropRadiusAndSelectedRow() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let p = palette()
                p.refreshRoast()
                XCTAssertTrue(p.isRoastBackdropVisibleForTesting)
                XCTAssertEqual(p.backdropRadiusForTesting, 16)
                XCTAssertTrue(p.rowViewForTesting(0) is PaletteRoastRowView)
                XCTAssertTrue(p.rowViewForTesting(1) is PaletteRoastRowView)
                XCTAssertEqual(p.selectedRowForTesting, 0)
            }
        }
    }

    func testPaletteNonRoastIsUnchanged() {
        RoastTestTheme.with(dark: true, roast: false) {
            let p = palette()
            p.refreshRoast()
            XCTAssertFalse(p.isRoastBackdropVisibleForTesting)
            XCTAssertEqual(p.backdropRadiusForTesting, 0)
            XCTAssertFalse(p.rowViewForTesting(0) is PaletteRoastRowView)
            XCTAssertEqual(p.panel.contentView?.layer?.masksToBounds ?? false, false)
        }
    }

    func testPaletteFlipsOnABuiltInstance() {
        var p: PaletteController!
        RoastTestTheme.with(dark: true, roast: false) { p = palette(); p.refreshRoast() }
        RoastTestTheme.with(dark: true, roast: true) {
            p.refreshRoast()
            XCTAssertTrue(p.isRoastBackdropVisibleForTesting)
            XCTAssertEqual(p.backdropRadiusForTesting, 16)
            XCTAssertTrue(p.rowViewForTesting(0) is PaletteRoastRowView)
        }
        RoastTestTheme.with(dark: true, roast: false) {
            p.refreshRoast()
            XCTAssertFalse(p.isRoastBackdropVisibleForTesting)
            XCTAssertEqual(p.backdropRadiusForTesting, 0)
            XCTAssertFalse(p.rowViewForTesting(0) is PaletteRoastRowView)
        }
    }

    func testPaletteKeyboardNavigationStillWorksUnderRoastAndToday() {
        for roast in [true, false] {
            RoastTestTheme.with(dark: true, roast: roast) {
                let log = Log()
                let p = palette(log)
                p.refreshRoast()
                XCTAssertTrue(p.sendCommandForTesting(#selector(NSResponder.moveDown(_:))))
                XCTAssertEqual(p.selectedRowForTesting, 1)
                XCTAssertTrue(p.sendCommandForTesting(#selector(NSResponder.moveDown(_:))))
                XCTAssertTrue(p.sendCommandForTesting(#selector(NSResponder.moveDown(_:))))   // clamps at the last row
                XCTAssertEqual(p.selectedRowForTesting, 2)
                XCTAssertTrue(p.sendCommandForTesting(#selector(NSResponder.moveUp(_:))))
                XCTAssertEqual(p.selectedRowForTesting, 1)
                XCTAssertTrue(p.sendCommandForTesting(#selector(NSResponder.insertNewline(_:))))
                XCTAssertEqual(log.activated, ["Palette.swift"])
                XCTAssertFalse(p.panel.isVisible)
                XCTAssertTrue(p.sendCommandForTesting(#selector(NSResponder.cancelOperation(_:))))
                XCTAssertFalse(p.sendCommandForTesting(#selector(NSResponder.moveLeft(_:))))
            }
        }
    }

    func testPaletteSnapshots() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let p = palette()
                p.refreshRoast()
                p.table.selectRowIndexes([1], byExtendingSelection: false)
                ViewSnapshot.write(p.effect, size: NSSize(width: 640, height: 300), dark: dark, name: "sheet-palette-\(dark ? "dark" : "light")-roast")
            }
        }
    }

    // MARK: Task editor

    /// Lets SwiftUI build and update the hosted form.
    private func settle(_ view: NSView?) {
        for _ in 0..<6 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            view?.layoutSubtreeIfNeeded()
        }
    }

    private func presentTaskEditor() -> (TaskEditorSheet, NSWindow) {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        let sheet = TaskEditorSheet(task: nil) { _ in }
        sheet.present(in: win)
        settle(sheet.hostForTesting)
        return (sheet, win)
    }

    private func dismiss(_ sheet: TaskEditorSheet, _ win: NSWindow) { win.endSheet(sheet.panelForTesting); win.close() }

    private func keyOwners(_ buttons: [NSButton], _ key: String) -> Int { buttons.filter { $0.keyEquivalent == key }.count }

    func testTaskEditorRoastButtonsAndKeys() {
        RoastTestTheme.with(dark: true, roast: true) {
            let (sheet, win) = presentTaskEditor()
            defer { dismiss(sheet, win) }
            let all = dialogButtons(in: sheet.hostForTesting!)
            let roast = all.compactMap { $0 as? RoastButton }
            XCTAssertEqual(roast.map(\.title).sorted(), ["Cancel", "Create Task"])
            let cancel = roast.first { $0.title == "Cancel" }!, create = roast.first { $0.title == "Create Task" }!
            if case .text(let quiet) = cancel.kind { XCTAssertFalse(quiet) } else { XCTFail() }
            if case .primary(let sc) = create.kind { XCTAssertEqual(sc, "↩") } else { XCTFail() }
            XCTAssertEqual(create.keyEquivalent, "\r")
            XCTAssertEqual(cancel.keyEquivalent, "\u{1b}")
            XCTAssertEqual(keyOwners(all, "\r"), 1)
            XCTAssertEqual(keyOwners(all, "\u{1b}"), 1)
            XCTAssertFalse(create.isEnabled, "an empty title cannot be saved")
        }
    }

    func testTaskEditorNonRoastHasNoRoastButtons() {
        RoastTestTheme.with(dark: false, roast: false) {
            let (sheet, win) = presentTaskEditor()
            defer { dismiss(sheet, win) }
            XCTAssertTrue(dialogButtons(in: sheet.hostForTesting!).allSatisfy { !($0 is RoastButton) })
        }
    }

    func testTaskEditorFlipsOnABuiltInstance() {
        var made: (TaskEditorSheet, NSWindow)!
        RoastTestTheme.with(dark: true, roast: false) {
            made = presentTaskEditor()
            XCTAssertTrue(dialogButtons(in: made.0.hostForTesting!).allSatisfy { !($0 is RoastButton) })
        }
        defer { dismiss(made.0, made.1) }
        RoastTestTheme.with(dark: true, roast: true) {
            NotificationCenter.default.post(name: ThemeRegistry.didChange, object: nil)
            settle(made.0.hostForTesting)
            let all = dialogButtons(in: made.0.hostForTesting!)
            XCTAssertEqual(all.compactMap { $0 as? RoastButton }.count, 2)
            XCTAssertEqual(keyOwners(all, "\r"), 1)
        }
        RoastTestTheme.with(dark: true, roast: false) {
            NotificationCenter.default.post(name: ThemeRegistry.didChange, object: nil)
            settle(made.0.hostForTesting)
            XCTAssertTrue(dialogButtons(in: made.0.hostForTesting!).allSatisfy { !($0 is RoastButton) })
        }
    }

    func testRoastHeadingFontHelper() {
        RoastTestTheme.with(dark: true, roast: true) {
            XCTAssertEqual(DialogRoast.headingNSFont(dark: true, size: 17)?.familyName, "JetBrains Mono")
            XCTAssertEqual(DialogRoast.headingNSFont(dark: true, size: 21)?.pointSize, 21)
        }
        RoastTestTheme.with(dark: true, roast: false) {
            XCTAssertNil(DialogRoast.headingNSFont(dark: true, size: 17))
        }
    }

    func testTaskEditorSnapshots() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let (sheet, win) = presentTaskEditor()
                defer { dismiss(sheet, win) }
                let host = sheet.hostForTesting!
                ViewSnapshot.write(host, size: host.fittingSize, dark: dark, name: "sheet-taskeditor-\(dark ? "dark" : "light")-roast")
            }
        }
    }

    // MARK: Welcome window

    private func welcome() -> (NSHostingView<WelcomeView>, NSWindow) {
        let model = WelcomeModel()   // not reloaded: never reads the user's recent projects
        let host = NSHostingView(rootView: WelcomeView(model: model, open: { _ in }, browse: {}))
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 460), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = host
        settle(host)
        return (host, win)
    }

    func testWelcomeRoastButtonsAndKeys() {
        RoastTestTheme.with(dark: true, roast: true) {
            let (host, win) = welcome()
            defer { win.close() }
            let all = dialogButtons(in: host)
            let roast = all.compactMap { $0 as? RoastButton }
            XCTAssertEqual(roast.map(\.title), ["Open Folder…", "Database Explorer", "Settings & Plugins"])
            if case .primary(let sc) = roast[0].kind { XCTAssertEqual(sc, "⌘O") } else { XCTFail("Open Folder is primary") }
            XCTAssertEqual(roast[0].keyEquivalent, "o")
            XCTAssertEqual(roast[0].keyEquivalentModifierMask, [.command])
            for b in roast.dropFirst() { if case .text(let quiet) = b.kind { XCTAssertTrue(quiet) } else { XCTFail() } }
            XCTAssertTrue(roast.allSatisfy { $0.leadingImage != nil })
            XCTAssertEqual(keyOwners(all, "o"), 1)
            XCTAssertEqual(keyOwners(all, "\r"), 0)
        }
    }

    func testWelcomeNonRoastHasNoRoastButtons() {
        RoastTestTheme.with(dark: false, roast: false) {
            let (host, win) = welcome()
            defer { win.close() }
            XCTAssertTrue(dialogButtons(in: host).allSatisfy { !($0 is RoastButton) })
            XCTAssertEqual(keyOwners(dialogButtons(in: host), "o"), 0, "today's ⌘O is SwiftUI's shortcut, not an AppKit key equivalent")
        }
    }

    func testWelcomeFlipsOnABuiltInstance() {
        var made: (NSHostingView<WelcomeView>, NSWindow)!
        RoastTestTheme.with(dark: true, roast: false) { made = welcome() }
        defer { made.1.close() }
        RoastTestTheme.with(dark: true, roast: true) {
            NotificationCenter.default.post(name: ThemeRegistry.didChange, object: nil)
            settle(made.0)
            XCTAssertEqual(dialogButtons(in: made.0).compactMap { $0 as? RoastButton }.count, 3)
            XCTAssertEqual(keyOwners(dialogButtons(in: made.0), "o"), 1)
        }
        RoastTestTheme.with(dark: true, roast: false) {
            NotificationCenter.default.post(name: ThemeRegistry.didChange, object: nil)
            settle(made.0)
            XCTAssertTrue(dialogButtons(in: made.0).allSatisfy { !($0 is RoastButton) })
        }
    }

    func testWelcomeSnapshots() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let (host, win) = welcome()
                defer { win.close() }
                // The window paints the backdrop in the app; stand in for it so the dark snapshot has one.
                let backdrop = ThemedView(); backdrop.fill = { $0.panel }
                win.contentView = backdrop
                host.frame = NSRect(x: 0, y: 0, width: 760, height: 460); host.autoresizingMask = [.width, .height]
                backdrop.addSubview(host)
                ViewSnapshot.write(backdrop, size: NSSize(width: 760, height: 460), dark: dark, name: "sheet-welcome-\(dark ? "dark" : "light")-roast")
            }
        }
    }
}
