import XCTest
import AppKit
@testable import MokaApp
import MokaCore

/// Folio II: the six themes differ only in colour. The same project window laid out under every palette keeps the same
/// frames (±1 pt), the same fonts and the same controls.
@MainActor
final class FolioLayoutParityTests: XCTestCase {
    private var root = ""
    private var record: ProjectRecord!
    private var controllers: [ProjectWindowController] = []

    override func setUp() async throws {
        root = canonicalPath(NSTemporaryDirectory() + "folio-parity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root + "/src", withIntermediateDirectories: true)
        try "<?php\necho 1;\n".write(toFile: root + "/src/Cart.php", atomically: true, encoding: .utf8)
        record = ProjectRecord(name: "shop", rootPath: root)
    }

    override func tearDown() async throws {
        for c in controllers {
            for key in [c.leftToolKey, c.rightToolKey, c.agentsSourcesKey, c.agentsListModeKey] { UserDefaults.standard.removeObject(forKey: key) }
            c.close()
        }
        controllers = []
        let projects = AppEnvironment.shared.store.baseURL.appendingPathComponent("projects")
        for suffix in [".json", "-agents", "-tasks"] {
            try? FileManager.default.removeItem(at: projects.appendingPathComponent(record.id.uuidString + suffix))
        }
        try? FileManager.default.removeItem(atPath: root)
    }

    private struct Measure: Equatable {
        var frames: [String: NSRect]
        var fonts: [String: String]
        var topBarItems: [String]
        var stripeTools: [String]
    }

    private func measure(_ c: ProjectWindowController) -> Measure {
        let content = c.window!.contentView!
        func f(_ v: NSView) -> NSRect { v.convert(v.bounds, to: content) }
        var fonts: [String: String] = [:]
        func font(_ name: String, _ font: NSFont?) { fonts[name] = font.map { "\($0.familyName ?? "?") \($0.pointSize)" } ?? "nil" }
        font("statusPosition", c.statusBar.position.font)
        font("statusBranch", c.statusBar.branch.font)
        font("heading", UI.Font.heading(19))
        font("ui", UI.Font.ui(14))
        font("mono", UI.Font.monoUI(12))
        return Measure(
            frames: ["topBar": f(c.topBar), "leftStripe": f(c.leftStripe), "leftDock": f(c.leftDock),
                     "mainSurface": f(c.mainSurface), "statusBar": f(c.statusBar)],
            fonts: fonts,
            topBarItems: c.topBar.identifiers.map(\.rawValue),
            stripeTools: (c.leftStripe.topTools + c.leftStripe.bottomTools).map(\.rawValue))
    }

    func testEveryPaletteKeepsTheSameLayoutTypeAndControls() async throws {
        let registry = ThemeRegistry.shared
        let saved = registry.selection, savedAppearance = NSApplication.shared.appearance
        defer {
            var s = AppSettings(); s.lightThemeID = saved.light; s.darkThemeID = saved.dark
            registry.apply(settings: s)
            NSApp.appearance = savedAppearance
        }
        RoastTestTheme.registerRepoFonts()
        var measures: [(String, Measure)] = []
        for theme in BuiltInThemes.all {
            var s = AppSettings()
            if theme.isDark { s.darkThemeID = theme.id } else { s.lightThemeID = theme.id }
            registry.apply(settings: s)
            NSApp.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
            let c = ProjectWindowController(project: record)
            controllers.append(c)
            c.window?.setContentSize(NSSize(width: 1280, height: 716))
            await c.bootstrapTask?.value
            c.showTool(.project)
            c.openFile(root + "/src/Cart.php")
            ThemeApplier.reapplyAll()
            for _ in 0..<4 { c.window?.contentView?.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            measures.append((theme.id, measure(c)))
        }
        let (firstID, first) = try XCTUnwrap(measures.first)
        for (id, m) in measures.dropFirst() {
            XCTAssertEqual(m.fonts, first.fonts, "\(id) vs \(firstID): fonts")
            XCTAssertEqual(m.topBarItems, first.topBarItems, "\(id) vs \(firstID): top bar")
            XCTAssertEqual(m.stripeTools, first.stripeTools, "\(id) vs \(firstID): tool column")
            for (name, r) in first.frames {
                let o = try XCTUnwrap(m.frames[name])
                XCTAssertEqual(o.minX, r.minX, accuracy: 1, "\(id) \(name).minX"); XCTAssertEqual(o.minY, r.minY, accuracy: 1, "\(id) \(name).minY")
                XCTAssertEqual(o.width, r.width, accuracy: 1, "\(id) \(name).width"); XCTAssertEqual(o.height, r.height, accuracy: 1, "\(id) \(name).height")
            }
        }
        // Folio II values, the same for all: Fraunces headings, Instrument Sans interface, IBM Plex Mono code.
        XCTAssertTrue(first.fonts["heading"]?.hasPrefix("Inter Variable") ?? false, first.fonts["heading"] ?? "")
        XCTAssertTrue(first.fonts["ui"]?.hasPrefix("Inter Variable") ?? false, first.fonts["ui"] ?? "")
        XCTAssertTrue(first.fonts["mono"]?.hasPrefix("JetBrains Mono") ?? false, first.fonts["mono"] ?? "")
        let bar = try XCTUnwrap(first.frames["topBar"]).height
        XCTAssertTrue((44...56).contains(bar), "the top bar is one titlebar tall, \(bar)")
    }

    /// The top bar sits under the transparent titlebar: a click on its buttons reaches them, not the window frame.
    func testTopBarButtonsReceiveClicks() async throws {
        let c = ProjectWindowController(project: record)
        controllers.append(c)
        c.window?.setContentSize(NSSize(width: 1280, height: 716))
        await c.bootstrapTask?.value
        c.window?.layoutIfNeeded()
        let frameView = try XCTUnwrap(c.window?.contentView?.superview)
        let button = c.leftPanelButton
        let centre = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: frameView.superview ?? frameView)
        let hit = frameView.superview?.hitTest(centre) ?? frameView.hitTest(centre)
        XCTAssertTrue(hit === button || hit?.isDescendant(of: button) == true, "hit \(String(describing: hit))")
        let wasHidden = c.leftDock.isHidden
        button.performClick(nil)
        XCTAssertNotEqual(c.leftDock.isHidden, wasHidden, "the toggle works")
    }
}
