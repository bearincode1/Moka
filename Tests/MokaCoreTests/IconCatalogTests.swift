import XCTest
import AppKit
@testable import MokaCore

final class IconCatalogTests: XCTestCase {
    /// Folio II: every tool icon is a 20 pt line icon (template, tinted by state), the same in every theme.
    @MainActor func testEveryIconIsAFolioLineIconInEveryTheme() {
        let added: [ToolIcon] = [.review, .structure, .tests, .find, .newSession, .beans]
        for i in added { XCTAssertTrue(ToolIcon.allCases.contains(i), "\(i)") }
        for t in BuiltInThemes.all {
            for i in ToolIcon.allCases {
                let img = IconCatalog.image(i, for: t)
                XCTAssertNotNil(img, "\(t.id) \(i)")
                if IconCatalog.folioSource(i).folio != nil {
                    XCTAssertEqual(img?.size, NSSize(width: 20, height: 20), "\(t.id) \(i)")
                } else {   // the few tools the kit has no line icon for use a regular-weight symbol of the same scale
                    XCTAssertLessThanOrEqual(max(img?.size.width ?? 99, img?.size.height ?? 99), 24, "\(t.id) \(i)")
                }
                XCTAssertEqual(img?.isTemplate, true, "\(t.id) \(i)")
            }
        }
    }

    @MainActor func testPalettesShareTheIcons() {
        let d = IconCatalog.image(.tasks, for: BuiltInThemes.darkRoast)?.tiffRepresentation
        let l = IconCatalog.image(.tasks, for: BuiltInThemes.glassLight)?.tiffRepresentation
        XCTAssertNotNil(d)
        XCTAssertEqual(d, l)
    }

    @MainActor func testFallbackSymbolOnlyWhenTheSetHasNoIcon() {
        let folio = IconCatalog.image(.git, fallbackSymbol: "arrow.triangle.branch", theme: BuiltInThemes.glassDark)
        XCTAssertEqual(folio?.size, NSSize(width: 20, height: 20))
        XCTAssertEqual(folio?.isTemplate, true)
    }

    /// The kit's icons, and "compose", drawn in the same line for the pencil the kit has none of.
    func testEveryFolioIconFromTheKitIsBundled() {
        let kit = ["agents", "arrow", "back", "bell", "both", "branch", "check", "close", "compose", "cup", "db", "doc", "done", "down",
                   "folder", "git", "live", "lock", "map", "more", "next", "open", "panel", "pause", "play", "plus", "pulse",
                   "recipes", "refresh", "right", "search", "settings", "steps", "tasks", "terminal"]
        XCTAssertEqual(FolioIcons.names, kit)
    }

    @MainActor func testImageIsACopy() throws {
        let a = try XCTUnwrap(IconCatalog.image(.newSession, for: BuiltInThemes.darkRoast))
        let b = try XCTUnwrap(IconCatalog.image(.newSession, for: BuiltInThemes.darkRoast))
        XCTAssertFalse(a === b)
        a.size = NSSize(width: 13, height: 13)
        let c = try XCTUnwrap(IconCatalog.image(.newSession, for: BuiltInThemes.darkRoast))
        XCTAssertEqual(c.size, NSSize(width: 20, height: 20))
    }

    /// Contact sheet of every enamel icon in both sets, at 20 pt and 2x, on the panel colours.
    /// Writes `$MOKA_SNAPSHOT_DIR/icon-sheet.png`; does nothing when the variable is unset.
    @MainActor func testIconContactSheet() throws {
        guard let dir = ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"], !dir.isEmpty else { return }
        _ = NSApplication.shared
        let sheet = IconSheetView(sets: [
            (BuiltInThemes.darkRoast, NSColor(srgbRed: 0x2B / 255.0, green: 0x26 / 255.0, blue: 0x21 / 255.0, alpha: 1),
             NSColor(srgbRed: 0xED / 255.0, green: 0xE5 / 255.0, blue: 0xD8 / 255.0, alpha: 1)),
            (BuiltInThemes.lightRoast, NSColor(srgbRed: 0xFD / 255.0, green: 0xFB / 255.0, blue: 0xF7 / 255.0, alpha: 1),
             NSColor(srgbRed: 0x2A / 255.0, green: 0x23 / 255.0, blue: 0x1D / 255.0, alpha: 1)),
        ])
        RoastTestTheme.with(dark: true, roast: true) {
            ViewSnapshot.write(sheet, size: sheet.sheetSize, dark: true, name: "icon-sheet")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: (dir as NSString).appendingPathComponent("icon-sheet.png")))
    }
}

/// Draws one panel per icon set: a grid of cells, each with the icon at 16 pt, 20 pt and 40 pt (2x) and its name.
private final class IconSheetView: NSView {
    typealias IconSet = (theme: Theme, panel: NSColor, ink: NSColor)
    let sets: [IconSet]
    static let columns = 7, cell = NSSize(width: 100, height: 84), pad: CGFloat = 12
    var rows: Int { (ToolIcon.allCases.count + Self.columns - 1) / Self.columns }
    var panelHeight: CGFloat { CGFloat(rows) * Self.cell.height + Self.pad * 2 }
    var sheetSize: NSSize { NSSize(width: CGFloat(Self.columns) * Self.cell.width + Self.pad * 2, height: panelHeight * CGFloat(sets.count)) }

    init(sets: [IconSet]) { self.sets = sets; super.init(frame: .zero) }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        for (p, set) in sets.enumerated() {
            let top = CGFloat(p) * panelHeight
            set.panel.setFill()
            NSRect(x: 0, y: top, width: bounds.width, height: panelHeight).fill()
            for (n, icon) in ToolIcon.allCases.enumerated() {
                guard let img = IconCatalog.image(icon, for: set.theme) else { continue }
                let x = Self.pad + CGFloat(n % Self.columns) * Self.cell.width
                let y = top + Self.pad + CGFloat(n / Self.columns) * Self.cell.height
                for (side, origin) in [(CGFloat(16), NSPoint(x: x + 4, y: y + 16)), (20, NSPoint(x: x + 24, y: y + 14)), (40, NSPoint(x: x + 50, y: y + 4))] {
                    img.draw(in: NSRect(origin: origin, size: NSSize(width: side, height: side)),
                             from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                }
                let label = NSAttributedString(string: icon.rawValue, attributes: [
                    .font: NSFont.systemFont(ofSize: 10), .foregroundColor: set.ink.withAlphaComponent(0.75)])
                label.draw(at: NSPoint(x: x + 4, y: y + 54))
            }
        }
    }
}
