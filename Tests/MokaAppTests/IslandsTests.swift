import XCTest
import AppKit
@testable import MokaApp
@testable import MokaCore

/// A window with the project window's skeleton: stripe | [leftDock | [workspace / bottomDock] | rightDock] | stripe, status bar.
@MainActor
private final class Skeleton {
    let window: NSWindow
    let content = ThemedView()
    let leftStripe = ThemedView(), rightStripe = ThemedView(), statusBar = ThemedView()
    let mainSplit = ThemedSplitView(), rightSplit = ThemedSplitView()
    let leftDock = ThemedView(), rightDock = ThemedView(), bottomDock = ThemedView(), editor = ThemedView()
    let layout: IslandLayout

    init(width: CGFloat = 1000, height: CGFloat = 700, appearance: NSAppearance.Name = .darkAqua) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled, .resizable],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = content
        editor.fill = { $0.editor }
        leftStripe.rightBorder = true; rightStripe.leftBorder = true; statusBar.topBorder = true
        mainSplit.isVertical = true
        rightSplit.isVertical = false
        rightSplit.addArrangedSubview(editor); rightSplit.addArrangedSubview(bottomDock)
        mainSplit.addArrangedSubview(leftDock); mainSplit.addArrangedSubview(rightSplit); mainSplit.addArrangedSubview(rightDock)
        for v in [leftStripe, mainSplit, rightStripe, statusBar] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(v) }
        let top = mainSplit.topAnchor.constraint(equalTo: content.topAnchor)
        let leading = mainSplit.leadingAnchor.constraint(equalTo: leftStripe.trailingAnchor)
        let trailing = mainSplit.trailingAnchor.constraint(equalTo: rightStripe.leadingAnchor)
        let bottom = mainSplit.bottomAnchor.constraint(equalTo: statusBar.topAnchor)
        NSLayoutConstraint.activate([
            leftStripe.topAnchor.constraint(equalTo: content.topAnchor), leftStripe.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            leftStripe.bottomAnchor.constraint(equalTo: statusBar.topAnchor), leftStripe.widthAnchor.constraint(equalToConstant: 40),
            rightStripe.topAnchor.constraint(equalTo: content.topAnchor), rightStripe.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            rightStripe.bottomAnchor.constraint(equalTo: statusBar.topAnchor), rightStripe.widthAnchor.constraint(equalToConstant: 40),
            top, leading, trailing, bottom,
            statusBar.leadingAnchor.constraint(equalTo: content.leadingAnchor), statusBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: content.bottomAnchor), statusBar.heightAnchor.constraint(equalToConstant: 24),
        ])
        layout = IslandLayout(backdrop: content, chrome: [leftStripe, rightStripe, statusBar], splits: [mainSplit, rightSplit],
                              toolIslands: [leftDock, rightDock, bottomDock], editorIslands: [editor],
                              edges: [(top, 1), (leading, 1), (trailing, -1), (bottom, -1)])
        settle()
        mainSplit.setPosition(240, ofDividerAt: 0)
        mainSplit.setPosition(mainSplit.bounds.width - 260, ofDividerAt: 1)
        rightSplit.setPosition(rightSplit.bounds.height - 200, ofDividerAt: 0)
        settle()
    }

    func settle() {
        content.layoutSubtreeIfNeeded()
        mainSplit.adjustSubviews(); rightSplit.adjustSubviews()
        content.layoutSubtreeIfNeeded()
    }

    var islands: [ThemedView] { [leftDock, rightDock, bottomDock, editor] }
    func frameInContent(_ v: NSView) -> NSRect { v.convert(v.bounds, to: content) }

    func colour(_ v: ThemedView) -> String {
        ThemeColor.hex(v.fill(ChromeTheme.current(for: v)))
    }

    func png() throws -> Data {
        let rep = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: rep)
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }
}

@MainActor
final class IslandsTests: XCTestCase {
    private func theme(_ id: String) -> Theme { ThemeDerivation.complete(BuiltInThemes.all.first { $0.id == id }!) }

    func testOverrideResolution() {
        let r = ThemeRegistry()
        var s = AppSettings()
        s.darkThemeID = "moka-glass-dark"
        s.islandsOverride = nil; s.cornerRadiusOverride = nil; s.gapOverride = nil
        r.apply(settings: s)
        let base = r.resolvedStyle(dark: true, settings: s)
        XCTAssertTrue(base.islands)
        XCTAssertEqual(base.cornerRadius, 12)
        XCTAssertEqual(base.gap, 6)

        s.islandsOverride = false
        XCTAssertFalse(r.resolvedStyle(dark: true, settings: s).islands)
        s.cornerRadiusOverride = 4
        XCTAssertEqual(r.resolvedStyle(dark: true, settings: s).cornerRadius, 4)
        s.gapOverride = 2
        XCTAssertEqual(r.resolvedStyle(dark: true, settings: s).gap, 2)
        // Out-of-range overrides are clamped to the slider ranges.
        s.cornerRadiusOverride = 99; s.gapOverride = -5
        XCTAssertEqual(r.resolvedStyle(dark: true, settings: s).cornerRadius, 24)
        XCTAssertEqual(r.resolvedStyle(dark: true, settings: s).gap, 0)
        // The light slot (no islands by default) can be forced on.
        s.islandsOverride = true
        XCTAssertTrue(r.resolvedStyle(dark: false, settings: s).islands)

        // Old settings files decode without the new keys.
        let old = try! JSONDecoder().decode(AppSettings.self, from: Data(#"{"theme":"dark"}"#.utf8))
        XCTAssertNil(old.islandsOverride); XCTAssertNil(old.cornerRadiusOverride); XCTAssertNil(old.gapOverride)
    }

    func testIslandsOffMatchesToday() throws {
        let k = Skeleton()
        defer { k.window.close() }
        let frames = ([k.mainSplit, k.rightSplit] + k.islands as [NSView]).map(k.frameInContent)
        let colours = ([k.content, k.leftStripe, k.statusBar] + k.islands).map(k.colour)
        XCTAssertEqual(k.mainSplit.dividerThickness, 1)

        var on = theme("moka-glass-dark").style; on.islands = true
        k.layout.apply(on, theme: theme("moka-glass-dark"))
        k.settle()
        XCTAssertEqual(k.mainSplit.dividerThickness, 6)
        XCTAssertEqual(k.leftDock.cornerRadius, 12)

        var off = on; off.islands = false
        k.layout.apply(off, theme: theme("moka-glass-dark"))
        k.settle()
        XCTAssertEqual(k.mainSplit.dividerThickness, 1)
        XCTAssertEqual(k.rightSplit.dividerThickness, 1)
        XCTAssertTrue(k.islands.allSatisfy { $0.cornerRadius == 0 && $0.isOpaque })
        XCTAssertTrue(k.leftStripe.rightBorder && k.rightStripe.leftBorder && k.statusBar.topBorder, "borders restored")
        XCTAssertEqual(([k.mainSplit, k.rightSplit] + k.islands as [NSView]).map(k.frameInContent), frames)
        XCTAssertEqual(([k.content, k.leftStripe, k.statusBar] + k.islands).map(k.colour), colours)
    }

    func testIslandsOnSeparatesSurfacesOverTheBackdrop() throws {
        let k = Skeleton()
        defer { k.window.close() }
        let t = theme("moka-glass-dark")
        k.layout.apply(t.style, theme: t)
        k.settle()
        XCTAssertEqual(k.colour(k.content), t.style.windowBackground)
        XCTAssertEqual(k.colour(k.leftStripe), t.style.windowBackground, "stripes sit on the backdrop")
        XCTAssertFalse(k.leftStripe.rightBorder || k.rightStripe.leftBorder || k.statusBar.topBorder, "no 1px lines on the backdrop")
        // Distinct tool window background: 3% lighter than the editor in a dark theme.
        let editor = try XCTUnwrap(ThemeColor.parse(t.chrome["editor"]!))
        let tool = try XCTUnwrap(ThemeColor.parse(k.colour(k.leftDock)))
        XCTAssertGreaterThan(Contrast.luminance(tool), Contrast.luminance(editor))
        // The outer gap: the split is inset from the stripes and the status bar.
        let split = k.frameInContent(k.mainSplit), stripe = k.frameInContent(k.leftStripe)
        XCTAssertEqual(split.minX - stripe.maxX, 6, accuracy: 0.5)
        // The inner gaps: dividers are as wide as the gap.
        XCTAssertEqual(k.frameInContent(k.editor).minX - k.frameInContent(k.leftDock).maxX, 6, accuracy: 0.5)
        XCTAssertEqual(k.frameInContent(k.editor).minY - k.frameInContent(k.bottomDock).maxY, 6, accuracy: 0.5)
    }

    func testCollapsedAndNarrowDocks() throws {
        let k = Skeleton(width: 600, height: 420)
        defer { k.window.close() }
        k.leftDock.isHidden = true
        k.settle()
        k.rightSplit.setPosition(k.rightSplit.bounds.height, ofDividerAt: 0)   // bottom dock squeezed to 0
        let t = theme("moka-glass-dark")
        k.layout.apply(t.style, theme: t)
        k.settle()

        let bounds = k.content.bounds
        let visible = k.islands.filter { !$0.isHidden && $0.frame.width > 0 && $0.frame.height > 0 }
        XCTAssertFalse(visible.isEmpty)
        for v in k.islands where !v.isHidden {
            let f = k.frameInContent(v)
            XCTAssertGreaterThanOrEqual(f.width, 0); XCTAssertGreaterThanOrEqual(f.height, 0)
            XCTAssertGreaterThanOrEqual(f.minX, 0); XCTAssertGreaterThanOrEqual(f.minY, 0)
            XCTAssertLessThanOrEqual(f.maxX, bounds.maxX + 0.5); XCTAssertLessThanOrEqual(f.maxY, bounds.maxY + 0.5)
        }
        for (i, a) in visible.enumerated() {
            for b in visible[(i + 1)...] {
                XCTAssertFalse(k.frameInContent(a).insetBy(dx: 0.5, dy: 0.5).intersects(k.frameInContent(b)), "islands overlap")
            }
        }
        // A gap of 0 is a valid choice: surfaces touch but never overlap, and the radius still applies.
        var tight = t.style; tight.gap = 0
        k.layout.apply(tight, theme: t)
        k.settle()
        XCTAssertEqual(k.mainSplit.dividerThickness, 0)
        XCTAssertEqual(k.frameInContent(k.mainSplit).minX, k.frameInContent(k.leftStripe).maxX, accuracy: 0.5)
    }

    func testIslandsSnapshot() throws {
        for (dark, id) in [(true, "moka-glass-dark"), (false, "moka-glass-light")] {
            for on in [true, false] {
                let k = Skeleton(appearance: dark ? .darkAqua : .aqua)
                defer { k.window.close() }
                let t = theme(id)
                var style = t.style; style.islands = on
                k.layout.apply(style, theme: t)
                k.settle()
                let png = try k.png()
                XCTAssertGreaterThan(png.count, 1000)
                if let out = ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] {
                    try png.write(to: URL(fileURLWithPath: out).appendingPathComponent("islands-\(dark ? "dark" : "light")-\(on ? "on" : "off").png"))
                }
            }
        }
    }
}
