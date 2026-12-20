import XCTest
import AppKit
@testable import MokaApp
@testable import MokaCore
@testable import MokaEditor

@MainActor
final class VibrancyTests: XCTestCase {
    private func window() -> (NSWindow, ThemedView, ThemedView) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled, .resizable],
                         backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        let content = ThemedView(), stripe = ThemedView(frame: NSRect(x: 0, y: 0, width: 40, height: 300))
        content.addSubview(stripe)
        w.contentView = content
        return (w, content, stripe)
    }
    private func style(_ material: String, chrome: Double = 0.9, editor: Double = 1) -> ThemeStyle {
        var s = ThemeStyle(); s.material = material; s.chromeOpacity = chrome; s.editorOpacity = editor; return s
    }

    func testMaterialInstallsEffectViewAndMakesWindowNonOpaque() throws {
        let (w, content, stripe) = window()
        defer { w.close() }
        let v = WindowVibrancy(window: w, content: content, translucent: [content, stripe])
        v.apply(style("underWindow"), opaqueBackground: .black, roast: nil)

        let effect = try XCTUnwrap(w.contentView as? NSVisualEffectView)
        XCTAssertEqual(effect.material, .underWindowBackground)
        XCTAssertEqual(effect.blendingMode, .behindWindow)
        XCTAssertTrue(content.superview === effect)
        XCTAssertEqual(content.frame, effect.bounds)
        XCTAssertFalse(w.isOpaque)
        XCTAssertEqual(w.backgroundColor.alphaComponent, 0)
        XCTAssertEqual(content.fillAlpha, 0.9, accuracy: 0.001)
        XCTAssertFalse(content.isOpaque); XCTAssertFalse(stripe.isOpaque)

        // Each material maps to its NSVisualEffectView material; switching keeps the one effect view.
        for (name, m) in [("sidebar", NSVisualEffectView.Material.sidebar), ("headerView", .headerView), ("popover", .popover)] {
            v.apply(style(name), opaqueBackground: .black, roast: nil)
            XCTAssertTrue(w.contentView === effect)
            XCTAssertEqual(effect.material, m)
        }
    }

    func testRoastInstallsOneBackdropUnderContent() throws {
        let (w, content, stripe) = window(); defer { w.close() }
        let v = WindowVibrancy(window: w, content: content, translucent: [content, stripe])
        let roast = try XCTUnwrap(RoastStyle.for(BuiltInThemes.darkRoast))
        v.apply(BuiltInThemes.darkRoast.style, opaqueBackground: .black, roast: roast)
        v.apply(BuiltInThemes.darkRoast.style, opaqueBackground: .black, roast: roast)
        XCTAssertEqual(content.subviews.filter { $0 is PaintedBackdropView }.count, 1)
        XCTAssertTrue(content.subviews.first is PaintedBackdropView)
        XCTAssertEqual(stripe.fillAlpha, CGFloat(BuiltInThemes.darkRoast.style.chromeOpacity), accuracy: 0.001, "Folio: opaque")
        XCTAssertEqual(content.fillAlpha, 0)
        XCTAssertTrue(w.isOpaque)
        XCTAssertTrue(w.contentView === content)
    }

    /// Renders the view and returns the alpha of its centre pixel (0 = nothing drawn).
    private func centreAlpha(_ v: NSView) throws -> CGFloat {
        let rep = try XCTUnwrap(v.bitmapImageRepForCachingDisplay(in: v.bounds))
        v.cacheDisplay(in: v.bounds, to: rep)
        return try XCTUnwrap(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)).alphaComponent
    }

    func testRoastLeftDockHasNoBackground() throws {
        let (w, content, stripe) = window(); defer { w.close() }
        let dock = ThemedView(frame: NSRect(x: 0, y: 0, width: 200, height: 300))
        let leftStripe = ThemedView(frame: NSRect(x: 0, y: 0, width: 40, height: 300))
        for v in [dock, leftStripe] { v.usesWindowBackdrop = true; content.addSubview(v) }
        let v = WindowVibrancy(window: w, content: content, translucent: [content, stripe])
        let roast = try XCTUnwrap(RoastStyle.for(BuiltInThemes.darkRoast))
        v.apply(BuiltInThemes.darkRoast.style, opaqueBackground: .black, roast: roast)
        for view in [dock, leftStripe] {
            XCTAssertEqual(view.fillAlpha, 1)
            XCTAssertEqual(try centreAlpha(view), 0, accuracy: 0.001, "left dock/stripe draw nothing under a roast")
        }
    }

    func testMaterialOrNonRoastRemovesBackdrop() throws {
        let (w, content, stripe) = window(); defer { w.close() }
        let v = WindowVibrancy(window: w, content: content, translucent: [content, stripe])
        let roast = try XCTUnwrap(RoastStyle.for(BuiltInThemes.darkRoast))
        v.apply(BuiltInThemes.darkRoast.style, opaqueBackground: .black, roast: roast)
        v.apply(style("sidebar"), opaqueBackground: .black, roast: roast)
        XCTAssertTrue(w.contentView is NSVisualEffectView)
        XCTAssertTrue(content.subviews.filter { $0 is PaintedBackdropView }.isEmpty)
        v.apply(BuiltInThemes.darkRoast.style, opaqueBackground: .black, roast: roast)
        XCTAssertTrue(w.contentView === content)
        XCTAssertEqual(content.subviews.filter { $0 is PaintedBackdropView }.count, 1)
        v.apply(style("none"), opaqueBackground: .black, roast: nil)
        XCTAssertTrue(content.subviews.filter { $0 is PaintedBackdropView }.isEmpty)
        XCTAssertEqual(stripe.fillAlpha, 1)
        XCTAssertEqual(content.fillAlpha, 1)
    }

    func testFirstResponderSurvivesRoastToggle() throws {
        let (w, content, stripe) = window(); defer { w.close() }
        let field = NSTextField(frame: NSRect(x: 50, y: 50, width: 100, height: 20))
        content.addSubview(field)
        XCTAssertTrue(w.makeFirstResponder(field))
        let editor = try XCTUnwrap(w.fieldEditor(false, for: field))
        let v = WindowVibrancy(window: w, content: content, translucent: [content, stripe])
        let roast = try XCTUnwrap(RoastStyle.for(BuiltInThemes.lightRoast))
        for r in [roast, nil, roast] as [RoastStyle?] {
            v.apply(BuiltInThemes.lightRoast.style, opaqueBackground: .black, roast: r)
            XCTAssertTrue(w.firstResponder === editor || w.firstResponder === field)
        }
    }

    func testLightDarkRoastReusesView() throws {
        let (w, content, stripe) = window(); defer { w.close() }
        let v = WindowVibrancy(window: w, content: content, translucent: [content, stripe])
        v.apply(BuiltInThemes.darkRoast.style, opaqueBackground: .black, roast: RoastStyle.for(BuiltInThemes.darkRoast))
        let first = try XCTUnwrap(content.subviews.first as? PaintedBackdropView)
        XCTAssertEqual(first.backdrop, .dark)
        v.apply(BuiltInThemes.lightRoast.style, opaqueBackground: .white, roast: RoastStyle.for(BuiltInThemes.lightRoast))
        XCTAssertTrue(content.subviews.first === first)
        XCTAssertEqual(first.backdrop, .light)
    }

    func testNestedNavigationListShowsBackdropBehindItsPanelFill() throws {
        let (window, backdrop, rail) = window()
        defer { window.close() }
        backdrop.fill = { _ in .red }
        rail.usesWindowBackdrop = true
        let list = ThemedView(frame: rail.bounds)
        rail.addSubview(list)

        XCTAssertFalse(list.isOpaque)
        let bitmap = try XCTUnwrap(backdrop.bitmapImageRepForCachingDisplay(in: backdrop.bounds))
        backdrop.cacheDisplay(in: backdrop.bounds, to: bitmap)
        let listPixel = try XCTUnwrap(bitmap.colorAt(x: 10, y: 10))
        let backdropPixel = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: 10))
        XCTAssertEqual(listPixel, backdropPixel)
    }

    func testNoneRestoresOpaqueWindow() throws {
        let (w, content, stripe) = window()
        defer { w.close() }
        let v = WindowVibrancy(window: w, content: content, translucent: [content, stripe])
        v.apply(style("popover", chrome: 0.7), opaqueBackground: .black, roast: nil)
        v.apply(style("none", chrome: 0.7), opaqueBackground: .red, roast: nil)

        XCTAssertTrue(w.contentView === content)
        XCTAssertTrue(w.isOpaque)
        XCTAssertEqual(w.backgroundColor, .red)
        XCTAssertEqual(content.fillAlpha, 1, "opacity only applies over a material")
        XCTAssertTrue(content.isOpaque); XCTAssertTrue(stripe.isOpaque)
        // An unknown material is treated as none.
        v.apply(style("glitter"), opaqueBackground: .red, roast: nil)
        XCTAssertTrue(w.contentView === content)
        XCTAssertTrue(w.isOpaque)
    }

    func testOpacityMakesThemedViewsNonOpaque() throws {
        let v = ThemedView(frame: NSRect(x: 0, y: 0, width: 4, height: 4))
        v.fill = { _ in .red }
        XCTAssertTrue(v.isOpaque)
        v.fillAlpha = 0.6
        XCTAssertFalse(v.isOpaque)
        let rep = try XCTUnwrap(v.bitmapImageRepForCachingDisplay(in: v.bounds))
        v.cacheDisplay(in: v.bounds, to: rep)
        XCTAssertEqual(try XCTUnwrap(rep.colorAt(x: 1, y: 1)).alphaComponent, 0.6, accuracy: 0.02)

        // Resolution: overrides win and are clamped to 0.5–1.0; unknown materials resolve to none.
        let r = ThemeRegistry()
        var s = AppSettings()
        s.materialOverride = "sidebar"; s.chromeOpacityOverride = 0.2; s.editorOpacityOverride = 1.5
        let st = r.resolvedStyle(dark: true, settings: s)
        XCTAssertEqual(st.material, "sidebar"); XCTAssertEqual(st.chromeOpacity, 0.5); XCTAssertEqual(st.editorOpacity, 1.0)
        s.materialOverride = "glitter"
        XCTAssertEqual(r.resolvedStyle(dark: true, settings: s).material, "none")
        let old = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertNil(old.materialOverride); XCTAssertNil(old.chromeOpacityOverride); XCTAssertNil(old.editorOpacityOverride)
    }

    func testEditorOpacityWarning() throws {
        var settings = AppSettings()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vibrancy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let registry = ThemeRegistry()
        let model = AppearanceModel(store: ThemeStore(directory: dir, registry: registry), registry: registry,
                                    readSettings: { settings }, writeSettings: { $0(&settings) }, reapply: {})
        model.material = "underWindow"
        model.editorOpacity = 0.9
        XCTAssertNil(model.editorOpacityWarning)
        model.editorOpacity = 0.8
        XCTAssertEqual(settings.editorOpacityOverride, 0.8)
        XCTAssertNotNil(model.editorOpacityWarning)
        model.material = "none"
        XCTAssertNil(model.editorOpacityWarning, "no material, nothing shows through")

        // The editor draws its background at the editor opacity.
        let editor = CodeEditorView(language: .plain, settings: AppSettings())
        editor.backgroundOpacity = 0.8
        XCTAssertEqual(editor.editorTextView.backgroundColor.alphaComponent, 0.8, accuracy: 0.01)
        editor.backgroundOpacity = 1
        XCTAssertEqual(editor.editorTextView.backgroundColor.alphaComponent, 1, accuracy: 0.01)
    }

    func testOpacityAppliesOverMaterialOrRoastBackdrop() {
        var none = ThemeStyle(); none.material = "none"; none.islands = true
        var mat = none; mat.material = "sidebar"
        var noIslands = none; noIslands.islands = false
        let plain = BuiltInThemes.glassDark
        XCTAssertFalse(AppearanceModel.opacityApplies(style: none, theme: plain))
        XCTAssertTrue(AppearanceModel.opacityApplies(style: mat, theme: plain))
        for t in [BuiltInThemes.darkRoast, BuiltInThemes.lightRoast] {
            XCTAssertFalse(AppearanceModel.opacityApplies(style: none, theme: t), "Folio II: a matte frame, nothing shows through")
            XCTAssertFalse(AppearanceModel.opacityApplies(style: noIslands, theme: t), "no islands, no backdrop")
        }
    }
}
