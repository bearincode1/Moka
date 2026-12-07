import XCTest
import AppKit
import SwiftUI
@testable import MokaApp
@testable import MokaCore

@MainActor
final class AppearanceSettingsTests: XCTestCase {
    private var dir: URL!
    private var settings = AppSettings()
    private var reapplies = 0

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("appearance-\(UUID().uuidString)")
        settings = AppSettings()
        reapplies = 0
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func make() -> (AppearanceModel, ThemeStore) {
        let registry = ThemeRegistry()
        let store = ThemeStore(directory: dir, registry: registry)
        let model = AppearanceModel(store: store, registry: registry,
                                    readSettings: { [unowned self] in self.settings },
                                    writeSettings: { [unowned self] change in change(&self.settings) },
                                    reapply: { [unowned self] in self.reapplies += 1 })
        return (model, store)
    }

    private func write(_ name: String, _ json: String) throws -> URL {
        let src = FileManager.default.temporaryDirectory.appendingPathComponent("appearance-src-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: src) }
        let url = src.appendingPathComponent(name)
        try json.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testPickersFilterByAppearance() throws {
        let (model, store) = make()
        try store.save(Theme(id: "my-dark", name: "My Dark", isDark: true))
        try store.save(Theme(id: "my-light", name: "My Light", isDark: false))
        model.refresh()

        XCTAssertFalse(model.lightThemes.isEmpty)
        XCTAssertFalse(model.darkThemes.isEmpty)
        XCTAssertTrue(model.lightThemes.allSatisfy { !$0.isDark })
        XCTAssertTrue(model.darkThemes.allSatisfy { $0.isDark })
        XCTAssertTrue(model.darkThemes.contains { $0.id == "my-dark" })
        XCTAssertTrue(model.lightThemes.contains { $0.id == "my-light" })
        XCTAssertTrue(model.darkThemes.contains { $0.id == "catppuccin-mocha" })
        XCTAssertTrue(model.lightThemes.contains { $0.id == "catppuccin-latte" })

        model.setThemeID("my-dark", dark: true)
        XCTAssertEqual(settings.darkThemeID, "my-dark")
        XCTAssertEqual(reapplies, 1)
    }

    func testDeletingActiveThemeFallsBack() throws {
        let (model, store) = make()
        try store.save(Theme(id: "my-dark", name: "My Dark", isDark: true))
        // A user theme shadowing a built-in: deleting it must keep the slot (the built-in comes back).
        try store.save(Theme(id: BuiltInThemes.lightID, name: "Shadow", isDark: false))
        settings.darkThemeID = "my-dark"
        settings.lightThemeID = BuiltInThemes.lightID
        model.refresh()

        try model.delete(id: "my-dark")
        XCTAssertEqual(settings.darkThemeID, BuiltInThemes.darkID)
        XCTAssertNil(model.themes.first { $0.id == "my-dark" })
        XCTAssertGreaterThanOrEqual(reapplies, 1)

        try model.delete(id: BuiltInThemes.lightID)
        XCTAssertEqual(settings.lightThemeID, BuiltInThemes.lightID)
        XCTAssertEqual(model.kind(of: try XCTUnwrap(model.themes.first { $0.id == BuiltInThemes.lightID })), .builtIn)

        // Built-ins themselves cannot be deleted.
        XCTAssertThrowsError(try model.delete(id: "dracula"))
        XCTAssertNotNil(model.themes.first { $0.id == "dracula" })
    }

    func testImportDetectsFormat() throws {
        let (model, _) = make()
        let vscode = try write("neon-night-color-theme.json", """
        {
          // VS Code themes are JSONC
          "name": "Neon Night", "type": "dark",
          "colors": { "editor.background": "#101018", "editor.foreground": "#E0E0F0", },
          "tokenColors": [ { "scope": "keyword", "settings": { "foreground": "#FF55AA" } } ]
        }
        """)
        let summary = try model.importTheme(at: vscode)
        XCTAssertTrue(summary.contains("Neon Night"), summary)
        let neon = try XCTUnwrap(model.themes.first { $0.id == "neon-night" })
        XCTAssertTrue(neon.isDark)
        XCTAssertEqual(neon.tokens["keyword"], "#FF55AA")
        XCTAssertEqual(model.kind(of: neon), .imported)
        XCTAssertEqual(model.selectedID, "neon-night")

        let mokaTheme = try write("Paper.json", """
        { "name": "Paper", "isDark": false,
          "editor": { "background": "#FAFAF5", "foreground": "#202020" }, "tokens": { "keyword": "#0033AA" } }
        """)
        let summary2 = try model.importTheme(at: mokaTheme)
        XCTAssertTrue(summary2.contains("Paper"), summary2)
        let paper = try XCTUnwrap(model.themes.first { $0.id == "paper" })
        XCTAssertFalse(paper.isDark)
        XCTAssertEqual(paper.tokens["keyword"], "#0033AA")
        XCTAssertEqual(model.kind(of: paper), .imported)

        let junk = try write("junk.json", #"{ "hello": "world" }"#)
        XCTAssertThrowsError(try model.importTheme(at: junk))
    }

    func testDuplicateOfBuiltInIsEditable() throws {
        let (model, _) = make()
        let mocha = try XCTUnwrap(model.themes.first { $0.id == "catppuccin-mocha" })
        XCTAssertEqual(model.kind(of: mocha), .builtIn)
        XCTAssertFalse(model.isEditable(mocha))

        let copy = try model.duplicate(id: "catppuccin-mocha")
        XCTAssertNotEqual(copy.id, "catppuccin-mocha")
        XCTAssertEqual(copy.name, "Catppuccin Mocha Copy")
        XCTAssertEqual(model.selectedID, copy.id)
        let listed = try XCTUnwrap(model.themes.first { $0.id == copy.id })
        XCTAssertEqual(model.kind(of: listed), .custom)
        XCTAssertTrue(model.isEditable(listed))
        XCTAssertEqual(listed.chrome, mocha.chrome)
        XCTAssertEqual(listed.tokens, mocha.tokens)

        // Edit… on a built-in duplicates it first; on a user theme it edits in place.
        let editID = try model.editableID(for: "dracula")
        XCTAssertNotEqual(editID, "dracula")
        XCTAssertTrue(model.isEditable(try XCTUnwrap(model.themes.first { $0.id == editID })))
        XCTAssertEqual(try model.editableID(for: copy.id), copy.id)
    }

    func testIslandsOverridesWriteSettings() {
        let (model, _) = make()
        XCTAssertEqual(model.islandsMode, .themeDefault)
        model.islandsMode = .on
        XCTAssertEqual(settings.islandsOverride, true)
        model.islandsMode = .off
        XCTAssertEqual(settings.islandsOverride, false)
        model.islandsMode = .themeDefault
        XCTAssertNil(settings.islandsOverride)

        model.cornerRadius = 4
        model.gap = 2
        XCTAssertEqual(settings.cornerRadiusOverride, 4)
        XCTAssertEqual(settings.gapOverride, 2)
        model.useThemeIslandMetrics()
        XCTAssertNil(settings.cornerRadiusOverride)
        XCTAssertNil(settings.gapOverride)
        XCTAssertEqual(reapplies, 6)
    }

    /// Renders the tab in light and dark; writes PNGs to `MOKA_SNAPSHOT_DIR` when set.
    func testAppearanceSnapshot() throws {
        let (model, store) = make()
        try store.save(Theme(id: "my-dark", name: "My Dark", isDark: true, source: ThemeStore.duplicatePrefix + "dracula"))
        model.refresh()
        model.selectedID = "catppuccin-mocha"
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let host = NSHostingView(rootView: AppearanceSettingsView(model: model).padding(16).frame(width: 620, height: 520))
            host.frame = NSRect(x: 0, y: 0, width: 620, height: 520)
            host.appearance = NSAppearance(named: appearance)
            let w = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.contentView = host
            w.appearance = NSAppearance(named: appearance)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 1000)
            if let out = ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] {
                try png.write(to: URL(fileURLWithPath: out).appendingPathComponent("appearance-\(name).png"))
            }
            w.close()
        }
    }
}
