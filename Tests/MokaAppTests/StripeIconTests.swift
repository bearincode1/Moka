import XCTest
import AppKit
@testable import MokaApp
@testable import MokaCore

/// The Folio II tool column: one look in every theme, line icons tinted by state.
@MainActor
final class StripeIconTests: XCTestCase {
    private func pngData(_ img: NSImage?) -> Data? { img?.tiffRepresentation }

    func testRailUsesFolioLineIconsInEveryTheme() {
        for roast in [true, false] {
            RoastTestTheme.with(dark: true, roast: roast) {
                let b = StripeButton(tool: .git)
                XCTAssertNotNil(b.image)
                XCTAssertTrue(b.image!.isTemplate, "a line icon, tinted by state")
                XCTAssertEqual(b.frame.width, 35)
            }
        }
    }

    func testRailIconIsTheSameAcrossPalettes() {
        RoastTestTheme.with(dark: true, roast: false) {
            let b = StripeButton(tool: .agents)
            let before = pngData(b.image)
            var s = AppSettings()
            s.lightThemeID = BuiltInThemes.lightRoastID; s.darkThemeID = BuiltInThemes.darkRoastID
            ThemeRegistry.shared.apply(settings: s)
            NotificationCenter.default.post(name: ThemeRegistry.didChange, object: nil)
            XCTAssertEqual(pngData(b.image), before, "palettes change colour, not icons")
        }
    }

    func testIconButtonsHaveHumanAccessibilityLabels() {
        for roast in [true, false] {
            RoastTestTheme.with(dark: true, roast: roast) {
                for t in StatusBar.Tool.allCases {
                    XCTAssertEqual(StripeButton(tool: t).accessibilityLabel(), t.rawValue, "\(t) roast=\(roast)")
                }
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

    func testRailButtonsAreFullSizeAndDoNotOverlap() {
        RoastTestTheme.with(dark: true, roast: true) {
            let top: [StatusBar.Tool] = [.workflows, .agents, .taskManager, .project, .git, .review]
            let bottom: [StatusBar.Tool] = [.database, .containers, .terminal, .tests, .debug, .problems, .find]
            let stripe = ToolStripe(top: top, bottom: bottom, edge: .minX)
            stripe.frame = NSRect(x: 0, y: 0, width: ToolStripe.width, height: 640)
            stripe.layoutSubtreeIfNeeded()
            let buttons = stripe.subviews.flatMap { ($0 as? NSStackView)?.arrangedSubviews ?? [] }.compactMap { $0 as? StripeButton }
            XCTAssertEqual(buttons.count, top.count + bottom.count)
            for b in buttons { XCTAssertEqual(b.frame.size, NSSize(width: 35, height: 35), "\(b.tool)") }
            let frames = buttons.map { stripe.convert($0.frame, from: $0.superview) }
            for i in frames.indices { for j in frames.indices where j > i {
                XCTAssertFalse(frames[i].intersects(frames[j]), "\(buttons[i].tool) overlaps \(buttons[j].tool)")
            } }
        }
    }

    func testSnapshots() {
        func rail(_ dark: Bool, _ roast: Bool, _ name: String) {
            RoastTestTheme.with(dark: dark, roast: roast) {
                let stripe = ToolStripe(top: [.workflows, .agents, .taskManager, .project, .git, .review],
                                        bottom: [.database, .terminal, .problems, .tests, .debug], edge: .minX)
                stripe.setActive([.project]); stripe.setBadge(.agents, 3)
                ViewSnapshot.write(stripe, size: NSSize(width: ToolStripe.width, height: 560), dark: dark, name: name)
            }
        }
        rail(true, true, "rail-left-dark-roast")
        rail(false, true, "rail-left-light-roast")
        rail(true, false, "rail-left-moka-dark")
    }

    /// A short window closes the gaps instead of overlapping the two groups, and the column asks for the height it needs.
    func testShortColumnNeverOverlaps() {
        RoastTestTheme.with(dark: false, roast: true) {
            let top: [StatusBar.Tool] = [.workflows, .agents, .taskManager, .project, .git, .review]
            let bottom: [StatusBar.Tool] = [.database, .containers, .terminal, .tests, .debug, .problems, .find]
            let stripe = ToolStripe(top: top, bottom: bottom, edge: .minX)
            stripe.frame = NSRect(x: 0, y: 0, width: ToolStripe.width, height: stripe.minimumHeight)
            stripe.layoutSubtreeIfNeeded()
            let buttons = stripe.subviews.flatMap { ($0 as? NSStackView)?.arrangedSubviews ?? [] }
            let frames = buttons.map { stripe.convert($0.frame, from: $0.superview) }
            for i in frames.indices { for j in frames.indices where j > i { XCTAssertFalse(frames[i].intersects(frames[j])) } }
            XCTAssertLessThan(stripe.minimumHeight, 13 * 35 + 12 * 9, "the tight column is shorter than the roomy one")
        }
    }
}
