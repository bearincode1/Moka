import XCTest
import AppKit
@testable import MokaCore

@MainActor final class AlertPanelTests: XCTestCase {
    private func alert(_ buttons: [(String, Bool)], text: String = "Some text.") -> NSAlert {
        let a = NSAlert()
        a.messageText = "Question?"
        a.informativeText = text
        for (title, destructive) in buttons { a.addButton(withTitle: title).hasDestructiveAction = destructive }
        return a
    }

    func testTheAnswerIsTheOneOfTheAlert() {
        for index in 0..<3 {
            var got: NSApplication.ModalResponse?
            let p = AlertPanel(alert([("Save", false), ("Don't Save", true), ("Cancel", false)]))
            p.begin(for: nil) { got = $0 }
            p.buttons[index].performClick(nil)
            XCTAssertEqual(got?.rawValue, NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index)
        }
    }

    func testReturnNeverDestroys() {
        XCTAssertEqual(AlertPanel(alert([("Delete", true), ("Cancel", false)])).returnTakes, 1)
        XCTAssertEqual(AlertPanel(alert([("Keep Current", false), ("Revert", true)])).returnTakes, 0)
        XCTAssertEqual(AlertPanel(alert([("Publish", false), ("Cancel", false)])).returnTakes, 0)
        XCTAssertEqual(AlertPanel(alert([])).returnTakes, 0)
    }

    /// The keys as the window gets them, not only as the buttons declare them.
    func testReturnAndEscapeAsTyped() {
        func answer(_ buttons: [(String, Bool)], key: String, code: UInt16) -> Int? {
            var got: Int?
            let p = AlertPanel(alert(buttons))
            p.begin(for: nil) { got = $0.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue }
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: p.panel.windowNumber,
                                         context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!
            p.panel.sendEvent(event)
            if got == nil { p.finish(99); return nil }
            return got
        }
        let delete = [("Delete", true), ("Cancel", false)], save = [("Save", false), ("Cancel", false), ("Don't Save", true)]
        XCTAssertEqual(answer(delete, key: "\r", code: 36), 1)
        XCTAssertEqual(answer(delete, key: "\u{1b}", code: 53), 1)
        XCTAssertEqual(answer(save, key: "\r", code: 36), 0)
        XCTAssertEqual(answer(save, key: "\u{1b}", code: 53), 1)
        XCTAssertEqual(answer([("OK", false)], key: "\r", code: 36), 0)
    }

    /// Whatever order the alert was written in, the action is on the right and the way out beside it.
    func testTheActionIsOnTheRight() {
        for buttons in [[("Delete", true), ("Cancel", false)], [("Keep Current", false), ("Revert", true)], [("Push", false), ("Cancel", false)]] {
            let p = AlertPanel(alert(buttons))
            p.snapshotView.layoutSubtreeIfNeeded()
            let safe = p.buttons[p.roles.safe!], action = p.buttons[p.roles.action]
            XCTAssertLessThan(safe.convert(safe.bounds, to: nil).maxX, action.convert(action.bounds, to: nil).minX, "\(buttons)")
            XCTAssertEqual(safe.keyEquivalent, "\u{1b}")
        }
    }

    func testManyButtonsAndLongOutputStayInside() {
        let many = AlertPanel(alert((1...6).map { ("A rather long status name \($0)", false) } + [("Cancel", false)]))
        let long = AlertPanel(alert([("OK", false)], text: (0..<200).map { "line \($0)" }.joined(separator: "\n")))
        for p in [many, long] {
            let root = p.snapshotView
            root.layoutSubtreeIfNeeded()
            XCTAssertEqual(root.fittingSize.width, 440, accuracy: 0.5)
            XCTAssertLessThan(root.fittingSize.height, 420)
            for b in p.buttons { XCTAssertTrue(root.bounds.insetBy(dx: 20, dy: 16).contains(b.convert(b.bounds, to: root)), b.title) }
        }
        for dark in [false, true] {
            RoastTestTheme.with(dark: dark, roast: true) {
                for (name, a) in [("alert-delete", alert([("Delete", true), ("Cancel", false)], text: "The file goes to the Trash.")),
                                  ("alert-save", alert([("Save", false), ("Don't Save", true), ("Cancel", false)]))] {
                    let v = AlertPanel(a).snapshotView
                    ViewSnapshot.write(v, size: v.fittingSize, dark: dark, name: "\(name)-\(dark ? "dark" : "light")")
                }
            }
        }
    }
}
