import XCTest
import AppKit
@testable import IDEmApp
@testable import IDEmCore

@MainActor
final class StripeIconTests: XCTestCase {
    private func pngData(_ img: NSImage?) -> Data? { img?.tiffRepresentation }

    func testRailUsesEnamelUnderRoastAndSymbolOtherwise() {
        RoastTestTheme.with(dark: true, roast: true) {
            let b = StripeButton(tool: .git)
            XCTAssertNotNil(b.image)
            XCTAssertFalse(b.image!.isTemplate)
            XCTAssertEqual(b.frame.width, 34)
            XCTAssertNil(b.contentTintColor)
        }
        RoastTestTheme.with(dark: true, roast: false) {
            let b = StripeButton(tool: .git)
            let expected = NSImage(systemSymbolName: StatusBar.Tool.git.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
            XCTAssertEqual(pngData(b.image), pngData(expected))
            XCTAssertEqual(b.frame.width, 30)
        }
    }

    func testRailIconFollowsThemeSwitch() {
        RoastTestTheme.with(dark: true, roast: false) {
            let b = StripeButton(tool: .agents)
            let before = pngData(b.image)
            var s = AppSettings()
            s.lightThemeID = BuiltInThemes.lightRoastID; s.darkThemeID = BuiltInThemes.darkRoastID
            ThemeRegistry.shared.apply(settings: s)
            NotificationCenter.default.post(name: ThemeRegistry.didChange, object: nil)
            XCTAssertNotEqual(pngData(b.image), before)
            XCTAssertFalse(b.image!.isTemplate)
            s.lightThemeID = BuiltInThemes.lightID; s.darkThemeID = BuiltInThemes.darkID
            ThemeRegistry.shared.apply(settings: s)
            NotificationCenter.default.post(name: ThemeRegistry.didChange, object: nil)
            XCTAssertEqual(pngData(b.image), before)
        }
    }

    func testIconButtonsHaveHumanAccessibilityLabelsInBothThemes() {
        for roast in [true, false] {
            RoastTestTheme.with(dark: true, roast: roast) {
                for t in StatusBar.Tool.allCases {
                    XCTAssertEqual(StripeButton(tool: t).accessibilityLabel(), t.rawValue, "\(t) roast=\(roast)")
                }
                let b = EnamelToolbarButton(icon: .run, symbol: "play.fill", tip: "Run (⌃R)", tint: nil)
                XCTAssertEqual(b.accessibilityLabel(), "Run (⌃R)", "roast=\(roast)")
            }
        }
    }

    func testEveryToolHasAnIcon() {
        RoastTestTheme.with(dark: false, roast: true) {
            for t in StatusBar.Tool.allCases {
                XCTAssertNotNil(IconCatalog.image(t.icon, for: ThemeRegistry.shared.resolvedTheme(dark: false)), "\(t)")
                XCTAssertNotNil(StripeButton(tool: t).image, "\(t)")
            }
        }
        XCTAssertEqual(StatusBar.Tool.taskManager.icon, .tasks)
        XCTAssertEqual(StatusBar.Tool.tests.icon, .tests)
    }

    func testToolbarButtonUsesEnamelUnderRoast() {
        RoastTestTheme.with(dark: true, roast: true) {
            let b = EnamelToolbarButton(icon: .run, symbol: "play.fill", tip: "Run", tint: .green)
            XCTAssertFalse(b.image!.isTemplate)
            XCTAssertNil(b.contentTintColor)
        }
        RoastTestTheme.with(dark: true, roast: false) {
            let b = EnamelToolbarButton(icon: .run, symbol: "play.fill", tip: "Run", tint: .green)
            XCTAssertEqual(b.contentTintColor, .green)
        }
    }

    func testRoastRailButtonsAreFullSizeAndDoNotOverlap() {
        RoastTestTheme.with(dark: true, roast: true) {
            let top: [StatusBar.Tool] = [.agents, .project, .git, .review, .structure, .taskManager, .flows]
            let bottom: [StatusBar.Tool] = [.terminal, .find, .problems, .tests, .debug]
            let stripe = ToolStripe(top: top, bottom: bottom, edge: .minX)
            stripe.frame = NSRect(x: 0, y: 0, width: 48, height: 560)
            stripe.layoutSubtreeIfNeeded()
            let buttons = stripe.subviews.flatMap { ($0 as? NSStackView)?.arrangedSubviews ?? [] }.compactMap { $0 as? StripeButton }
            XCTAssertEqual(buttons.count, top.count + bottom.count)
            for b in buttons { XCTAssertEqual(b.frame.size, NSSize(width: 34, height: 34), "\(b.tool)") }
            let frames = buttons.map { stripe.convert($0.frame, from: $0.superview) }
            for i in frames.indices { for j in frames.indices where j > i {
                XCTAssertFalse(frames[i].intersects(frames[j]), "\(buttons[i].tool) overlaps \(buttons[j].tool)")
            } }
        }
    }

    func testSnapshots() {
        func rail(_ dark: Bool, _ roast: Bool, _ name: String) {
            RoastTestTheme.with(dark: dark, roast: roast) {
                let stripe = ToolStripe(top: [.agents, .project, .git, .review, .structure, .taskManager, .flows],
                                        bottom: [.terminal, .find, .problems, .tests, .debug], edge: .minX)
                stripe.setActive([.git]); stripe.setBadge(.agents, 3)
                ViewSnapshot.write(stripe, size: NSSize(width: 48, height: 560), dark: dark, name: name)
            }
        }
        rail(true, true, "rail-left-dark-roast")
        rail(false, true, "rail-left-light-roast")
        rail(true, false, "rail-left-idem-dark")
        func bar(_ dark: Bool, _ name: String) {
            RoastTestTheme.with(dark: dark, roast: true) {
                let stack = NSStackView()
                for (i, s, tint) in [(ToolIcon.run, "play.fill", ChromeTheme.hex(0x5FB865)), (.debug, "ladybug.fill", ChromeTheme.hex(0x5FB865)),
                                     (.stop, "stop.fill", ChromeTheme.hex(0xE55765)), (.search, "magnifyingglass", nil as NSColor?),
                                     (.compose, "square.and.pencil", nil), (.settings, "gearshape", nil)] {
                    let b = EnamelToolbarButton(icon: i, symbol: s, tip: s, tint: tint)
                    b.widthAnchor.constraint(equalToConstant: 28).isActive = true
                    stack.addArrangedSubview(b)
                }
                let host = ThemedView(); stack.translatesAutoresizingMaskIntoConstraints = false; host.addSubview(stack)
                NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 8),
                                             stack.centerYAnchor.constraint(equalTo: host.centerYAnchor)])
                ViewSnapshot.write(host, size: NSSize(width: 220, height: 40), dark: dark, name: name)
            }
        }
        bar(true, "toolbar-dark-roast"); bar(false, "toolbar-light-roast")
    }
}
