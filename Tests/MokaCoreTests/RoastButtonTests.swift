import XCTest
import AppKit
@testable import MokaCore

@MainActor final class RoastButtonTests: XCTestCase {
    private func rgb(_ c: NSColor) -> [Int] {
        let s = c.usingColorSpace(.sRGB)!
        return [s.redComponent, s.greenComponent, s.blueComponent].map { Int(($0 * 255).rounded()) }
    }

    func testKindSizesUnderRoast() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let icon = RoastButton(kind: .icon(.agents, fallbackSymbol: "star"), title: "", target: nil, action: nil)
                XCTAssertEqual(icon.intrinsicContentSize, NSSize(width: 34, height: 34))
                let text = RoastButton(kind: .text(quiet: true), title: "Cancel", target: nil, action: nil)
                let w = ("Cancel" as NSString).size(withAttributes: [.font: UI.Font.ui(13, .medium)]).width
                XCTAssertEqual(text.intrinsicContentSize.height, 30)
                XCTAssertEqual(text.intrinsicContentSize.width, ceil(w) + 28, accuracy: 0.5)
                let plain = RoastButton(kind: .primary(shortcut: nil), title: "Run", target: nil, action: nil)
                let withKey = RoastButton(kind: .primary(shortcut: "⌘↩"), title: "Run", target: nil, action: nil)
                XCTAssertEqual(plain.intrinsicContentSize.height, 30)
                XCTAssertGreaterThan(withKey.intrinsicContentSize.width, plain.intrinsicContentSize.width + 8)
            }
        }
    }

    func testSettingTitleAfterCreationUpdatesIntrinsicWidth() {
        RoastTestTheme.with(dark: true, roast: true) {
            let b = RoastButton(kind: .text(quiet: true), title: "Go", target: nil, action: nil)
            let short = b.intrinsicContentSize.width
            b.title = "A much longer title"
            let w = ("A much longer title" as NSString).size(withAttributes: [.font: UI.Font.ui(13, .medium)]).width
            XCTAssertGreaterThan(b.intrinsicContentSize.width, short + 20)
            XCTAssertEqual(b.intrinsicContentSize.width, ceil(w) + 28, accuracy: 0.5)
        }
    }

    func testNonRoastKeepsRoundedBezelAndSymbol() {
        RoastTestTheme.with(dark: false, roast: false) {
            let text = RoastButton(kind: .text(quiet: true), title: "Cancel", target: nil, action: nil)
            XCTAssertEqual(text.bezelStyle, .rounded)
            XCTAssertTrue(text.isBordered)
            let primary = RoastButton(kind: .primary(shortcut: "⌘↩"), title: "Run", target: nil, action: nil)
            XCTAssertEqual(primary.bezelStyle, .rounded)
            XCTAssertEqual(primary.keyEquivalent, "\r")
            let none = RoastButton(kind: .primary(shortcut: nil), title: "Run", target: nil, action: nil)
            XCTAssertEqual(none.keyEquivalent, "")
            let icon = RoastButton(kind: .icon(.agents, fallbackSymbol: "star"), title: "", target: nil, action: nil)
            XCTAssertFalse(icon.isBordered)
            XCTAssertNotNil(icon.image)
            XCTAssertTrue(icon.image?.isTemplate ?? false, "SF Symbol, not enamel")
        }
    }

    func testPrimaryColoursPerRoast() {
        let b = RoastButton(kind: .primary(shortcut: nil), title: "Run", target: nil, action: nil)
        XCTAssertEqual(rgb(b.fillColor(for: true)), [0xED, 0xE5, 0xD8])
        XCTAssertEqual(rgb(b.titleColor(for: true)), [0x1E, 0x1A, 0x16])
        XCTAssertEqual(rgb(b.fillColor(for: false)), [0x2A, 0x23, 0x1D])
        XCTAssertEqual(rgb(b.titleColor(for: false)), [0xFB, 0xF8, 0xF2])
    }

    func testDisabledDrawsAtReducedAlphaAndLabels() {
        RoastTestTheme.with(dark: true, roast: true) {
            let b = RoastButton(kind: .primary(shortcut: nil), title: "Run", target: nil, action: nil)
            XCTAssertEqual(b.drawAlpha, 1)
            b.isEnabled = false
            XCTAssertEqual(b.drawAlpha, 0.45)
            XCTAssertEqual(b.accessibilityLabel(), "Run")
            let i = RoastButton(kind: .icon(.agents, fallbackSymbol: "star"), title: "", target: nil, action: nil)
            XCTAssertEqual(i.accessibilityLabel(), ToolIcon.agents.rawValue)
            i.toolTip = "Agents"
            XCTAssertEqual(i.accessibilityLabel(), "Agents")
            XCTAssertFalse(i.image?.isTemplate ?? true, "enamel image under a roast")
        }
    }

    func testSnapshotRowOfAllKinds() {
        for (dark, name) in [(true, "buttons-dark-roast"), (false, "buttons-light-roast")] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let kinds: [(ButtonKind, String)] = [
                    (.icon(.agents, fallbackSymbol: "star"), ""), (.text(quiet: true), "Quiet"), (.text(quiet: false), "Plain"),
                    (.primary(shortcut: nil), "Primary"), (.primary(shortcut: "⌘↩"), "Run")]
                var buttons = kinds.map { RoastButton(kind: $0.0, title: $0.1, target: nil, action: nil) }
                let off = RoastButton(kind: .primary(shortcut: "⌘↩"), title: "Off", target: nil, action: nil)
                off.isEnabled = false
                buttons.append(off)
                let row = NSView(frame: NSRect(x: 0, y: 0, width: 560, height: 60))
                row.wantsLayer = true
                var x: CGFloat = 12
                for b in buttons {
                    let s = b.intrinsicContentSize
                    b.frame = NSRect(x: x, y: (60 - s.height) / 2, width: s.width, height: s.height)
                    row.addSubview(b); x += s.width + 12
                }
                let panel = ThemeRegistry.shared.resolvedChrome(dark: dark).panel
                row.layer?.backgroundColor = panel.cgColor
                ViewSnapshot.write(row, size: row.frame.size, dark: dark, name: name)
            }
        }
    }

    func testHoverClearsWhenTheButtonIsHidden() {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        let b = RoastButton(kind: .text(quiet: true), title: "Cancel", target: nil, action: nil)
        win.contentView?.addSubview(b)
        b.isHoveringForTesting = true
        b.isHidden = true
        XCTAssertFalse(b.isHoveringForTesting, "a hidden button keeps no hover")
        b.isHidden = false
        XCTAssertFalse(b.isHoveringForTesting)
    }
}
