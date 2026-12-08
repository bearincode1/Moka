import XCTest
import AppKit
import MokaCore
@testable import MokaDebug

/// The Debug panel's toolbar under the Roast themes and today's.
@MainActor
final class DebugRoastTests: XCTestCase {
    private func panel() -> DebugPanel {
        let p = DebugPanel(session: DebugSession(port: 59011))
        p.frame = NSRect(x: 0, y: 0, width: 900, height: 320)
        p.layoutSubtreeIfNeeded()
        return p
    }

    func testRoastUsesRoastButtonsAndQuietTabs() {
        RoastTestTheme.with(dark: true, roast: true) {
            let p = panel()
            p.applyRoastToolbar()
            let v = p.visibleActionButtonsForTesting
            XCTAssertEqual(v.count, 3, "resume, stop, path mappings")
            XCTAssertTrue(v.allSatisfy { $0 is RoastButton })
            let kinds = v.compactMap { ($0 as? RoastButton)?.kind }
            if case .icon(let i, _) = kinds[0] { XCTAssertEqual(i, .run) } else { XCTFail("resume is the run icon") }
            if case .icon(let i, _) = kinds[1] { XCTAssertEqual(i, .stop) } else { XCTFail("stop is the stop icon") }
            if case .text(let q) = kinds[2] { XCTAssertTrue(q) } else { XCTFail("path mappings is quiet text") }
            XCTAssertTrue(p.visibleContextControlForTesting is QuietSegmentedControl)
            XCTAssertEqual(p.visibleContextControlForTesting.selectedSegmentForTesting, 0)
        }
    }

    func testNonRoastKeepsToday() {
        RoastTestTheme.with(dark: false, roast: false) {
            let p = panel()
            p.applyRoastToolbar()
            let v = p.visibleActionButtonsForTesting
            XCTAssertEqual(v.count, 3)
            XCTAssertTrue(v.allSatisfy { !($0 is RoastButton) })
            XCTAssertTrue(v.contains { $0 is FlatButton })
            XCTAssertTrue(p.visibleContextControlForTesting is QuietSegmentedControl, "one segmented control in every theme")
        }
    }

    func testFlipBothWaysKeepsEnabledState() {
        var p: DebugPanel!
        RoastTestTheme.with(dark: true, roast: false) { p = panel(); p.applyRoastToolbar() }
        RoastTestTheme.with(dark: true, roast: true) {
            p.applyRoastToolbar()
            XCTAssertTrue(p.visibleActionButtonsForTesting.allSatisfy { $0 is RoastButton })
            // idle session: resume and stop are disabled in both sets
            XCTAssertFalse(p.visibleActionButtonsForTesting[0].isEnabled)
            XCTAssertFalse(p.visibleActionButtonsForTesting[1].isEnabled)
        }
        RoastTestTheme.with(dark: false, roast: false) {
            p.applyRoastToolbar()
            XCTAssertTrue(p.visibleActionButtonsForTesting.allSatisfy { !($0 is RoastButton) })
        }
    }

    func testSnapshots() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let p = panel()
                p.applyRoastToolbar()
                // The panel draws no background of its own (the host window does), so give it the panel colour.
                let host = ThemedView(frame: NSRect(x: 0, y: 0, width: 900, height: 320))
                p.frame = host.bounds; p.autoresizingMask = [.width, .height]
                host.addSubview(p)
                ViewSnapshot.write(host, size: NSSize(width: 900, height: 320), dark: dark, name: "screen-debug-panel-\(dark ? "dark" : "light")-roast")
            }
        }
    }
}

private extension NSView {
    var selectedSegmentForTesting: Int {
        (self as? QuietSegmentedControl)?.selectedSegment ?? (self as? NSSegmentedControl)?.selectedSegment ?? -1
    }
}

/// The Debug panel's panes sit on the theme surface: no system backgrounds, dividers or bezelled fields.
@MainActor
final class DebugSurfaceTests: XCTestCase {
    private func all<T: NSView>(_ type: T.Type, in v: NSView) -> [T] {
        ((v as? T).map { [$0] } ?? []) + v.subviews.flatMap { all(type, in: $0) }
    }

    func testPanesDrawNoSystemBackground() {
        for roast in [true, false] {
            RoastTestTheme.with(dark: true, roast: roast) {
                let p = DebugPanel(session: DebugSession(port: 59012))
                p.layoutSubtreeIfNeeded()
                let scrolls = all(NSScrollView.self, in: p)
                XCTAssertGreaterThanOrEqual(scrolls.count, 4)
                XCTAssertTrue(scrolls.allSatisfy { !$0.drawsBackground })
                XCTAssertTrue(all(NSTableView.self, in: p).allSatisfy { $0.backgroundColor == .clear })
                XCTAssertTrue(all(NSTextView.self, in: p).filter { !$0.isFieldEditor }.allSatisfy { !$0.drawsBackground })
                let splits = all(NSSplitView.self, in: p)
                XCTAssertFalse(splits.isEmpty)
                XCTAssertTrue(splits.allSatisfy { $0 is ThemedSplitView })
            }
        }
    }

    func testEvaluateAndWatchUseTheSharedFieldBox() {
        RoastTestTheme.with(dark: true, roast: true) {
            let p = DebugPanel(session: DebugSession(port: 59013))
            let boxes = all(FieldTextBox.self, in: p)
            XCTAssertEqual(boxes.map { $0.field.placeholderAttributedString?.string ?? $0.field.placeholderString }, ["Evaluate… (↩)", "Add watch (↩)"])
            XCTAssertTrue(all(NSTextField.self, in: p).filter(\.isEditable).allSatisfy { !$0.isBezeled })
        }
    }
}
