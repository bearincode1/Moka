import XCTest
import AppKit
import MokaCore
@testable import MokaDebug

/// The Debug panel's toolbar in Folio II.
@MainActor
final class DebugRoastTests: XCTestCase {
    private func panel() -> DebugPanel {
        let p = DebugPanel(session: DebugSession(port: 59011))
        p.frame = NSRect(x: 0, y: 0, width: 900, height: 320)
        p.layoutSubtreeIfNeeded()
        return p
    }

    /// One toolbar in every theme: Folio icon buttons for resume and stop, a secondary Path Mappings button and the
    /// quiet scope tabs.
    func testOneFolioToolbarInEveryTheme() {
        for (dark, roast) in [(true, true), (false, true), (false, false)] {
            RoastTestTheme.with(dark: dark, roast: roast) {
                let p = panel()
                let v = p.visibleActionButtonsForTesting
                XCTAssertEqual(v.count, 3, "resume, stop, path mappings")
                XCTAssertTrue(v[0] is FolioIconButton && v[1] is FolioIconButton)
                XCTAssertEqual(v.map(\.toolTip), ["Resume Program (F9)", "Stop (detach from the script)", nil])
                if case .text(let q)? = (v[2] as? RoastButton)?.kind { XCTAssertTrue(q) } else { XCTFail("path mappings is secondary") }
                XCTAssertTrue(p.visibleContextControlForTesting is QuietSegmentedControl)
                XCTAssertEqual(p.visibleContextControlForTesting.selectedSegmentForTesting, 0)
                // idle session: resume and stop are disabled
                XCTAssertFalse(v[0].isEnabled)
                XCTAssertFalse(v[1].isEnabled)
            }
        }
    }

    func testSnapshots() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let p = panel()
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
