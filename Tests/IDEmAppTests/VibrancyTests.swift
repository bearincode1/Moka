import XCTest
import AppKit
@testable import IDEmApp
@testable import IDEmCore
@testable import IDEmEditor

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
        v.apply(style("underWindow"), opaqueBackground: .black)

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
            v.apply(style(name), opaqueBackground: .black)
            XCTAssertTrue(w.contentView === effect)
            XCTAssertEqual(effect.material, m)
        }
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
        v.apply(style("popover", chrome: 0.7), opaqueBackground: .black)
        v.apply(style("none", chrome: 0.7), opaqueBackground: .red)

        XCTAssertTrue(w.contentView === content)
        XCTAssertTrue(w.isOpaque)
        XCTAssertEqual(w.backgroundColor, .red)
        XCTAssertEqual(content.fillAlpha, 1, "opacity only applies over a material")
        XCTAssertTrue(content.isOpaque); XCTAssertTrue(stripe.isOpaque)
        // An unknown material is treated as none.
        v.apply(style("glitter"), opaqueBackground: .red)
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

        // Resolution: overrides win and are clamped to 0.6–1.0; unknown materials resolve to none.
        let r = ThemeRegistry()
        var s = AppSettings()
        s.materialOverride = "sidebar"; s.chromeOpacityOverride = 0.2; s.editorOpacityOverride = 1.5
        let st = r.resolvedStyle(dark: true, settings: s)
        XCTAssertEqual(st.material, "sidebar"); XCTAssertEqual(st.chromeOpacity, 0.6); XCTAssertEqual(st.editorOpacity, 1.0)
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
}
