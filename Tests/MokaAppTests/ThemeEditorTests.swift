import XCTest
import AppKit
import SwiftUI
@testable import MokaApp
@testable import MokaCore
@testable import MokaEditor

@MainActor
final class ThemeEditorTests: XCTestCase {
    private var dir: URL!
    private var registry: ThemeRegistry!
    private var store: ThemeStore!
    private var reapplies = 0

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("theme-editor-\(UUID().uuidString)")
        registry = ThemeRegistry()
        store = ThemeStore(directory: dir, registry: registry)
        reapplies = 0
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func editor(for t: Theme, debounce: TimeInterval = 0.3) -> ThemeEditorModel {
        ThemeEditorModel(theme: t, store: store, registry: registry, debounce: debounce,
                         reapply: { [unowned self] in self.reapplies += 1 })
    }
    private func mochaCopy() throws -> Theme {
        try store.duplicate(XCTUnwrap(registry.theme(id: "catppuccin-mocha")), name: "Mocha Copy")
    }
    private func onDisk(_ id: String) throws -> Theme {
        try JSONDecoder().decode(Theme.self, from: Data(contentsOf: dir.appendingPathComponent("\(id).json")))
    }
    private func spin(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    /// Runs the main run loop until `done`, for at most `timeout`. Work left by earlier tests in the bundle can hold
    /// the main thread for most of a second, so a fixed spin can end before a debounce fires.
    private func spin(until done: () -> Bool, timeout: TimeInterval = 5) {
        let end = Date().addingTimeInterval(timeout)
        while !done() && Date() < end { spin(0.05) }
    }

    func testEditingAColourUpdatesPreviewAndSavesDebounced() throws {
        let copy = try mochaCopy()
        let m = editor(for: copy)
        let before = try onDisk(copy.id).editor["background"]

        m.setColor(NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1), section: .editor, key: "background")
        m.setColor(NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1), section: .editor, key: "background")
        // The preview follows at once…
        XCTAssertEqual(m.preview.theme.editor["background"], "#0000FF")
        // …the file only after the debounce.
        XCTAssertEqual(try onDisk(copy.id).editor["background"], before)
        XCTAssertEqual(reapplies, 0)

        spin(until: { reapplies > 0 })
        spin(0.6)   // long enough for a second save, if the two edits had scheduled two
        XCTAssertEqual(try onDisk(copy.id).editor["background"], "#0000FF")
        XCTAssertEqual(registry.theme(id: copy.id)?.editor["background"], "#0000FF")
        XCTAssertEqual(reapplies, 1, "two quick edits save (and re-apply) once")

        m.name = "Renamed"
        m.flush()
        XCTAssertEqual(try onDisk(copy.id).name, "Renamed")
        XCTAssertEqual(try onDisk(copy.id).id, copy.id, "renaming keeps the file")
    }

    func testResetToOriginal() throws {
        let mocha = try XCTUnwrap(registry.theme(id: "catppuccin-mocha"))
        let copy = try mochaCopy()
        let m = editor(for: copy)
        XCTAssertTrue(m.canReset)
        m.setColor(.red, section: .tokens, key: "keyword")
        m.name = "Mine"
        m.resetToOriginal()
        m.flush()
        let saved = try onDisk(copy.id)
        XCTAssertEqual(saved.tokens, mocha.tokens)
        XCTAssertEqual(saved.chrome, mocha.chrome)
        XCTAssertEqual(saved.editor, mocha.editor)
        XCTAssertEqual(saved.name, "Mine", "reset restores colours, not the name")
        XCTAssertEqual(saved.source, ThemeStore.duplicatePrefix + "catppuccin-mocha")

        // A theme that is not a duplicate of a built-in has nothing to reset to.
        try store.save(Theme(id: "imported", name: "Imported", isDark: true, source: "vscode:Imported"))
        XCTAssertFalse(editor(for: try XCTUnwrap(registry.theme(id: "imported"))).canReset)
    }

    func testContrastWarningsAppear() throws {
        let m = editor(for: try mochaCopy())
        XCTAssertNil(m.backdropWarning)
        XCTAssertTrue(m.tokenWarnings.isEmpty, "a fresh copy of a built-in has no warnings: \(m.tokenWarnings)")

        let bg = try XCTUnwrap(ThemeColor.parse(m.completed.editor["background"]!))
        m.setColor(bg, section: .tokens, key: "keyword")
        XCTAssertNotNil(m.tokenWarnings["keyword"])

        let panel = try XCTUnwrap(ThemeColor.parse(m.completed.chrome["panel"]!))
        m.setBackdrop(panel)
        XCTAssertNotNil(m.backdropWarning)
        m.setBackdrop(nil)
        XCTAssertNil(m.backdropWarning, "a derived backdrop always meets the floor")
    }

    func testPreviewUsesRealLexer() throws {
        let mocha = ThemeDerivation.complete(try XCTUnwrap(registry.theme(id: "catppuccin-mocha")))
        let preview = ThemePreviewView(theme: mocha)
        let snippet = preview.snippet
        let text = snippet.string as NSString
        XCTAssertGreaterThanOrEqual(text.components(separatedBy: "\n").count, 12)

        func colour(of word: String) throws -> String {
            let r = text.range(of: word)
            XCTAssertNotEqual(r.location, NSNotFound, word)
            let c = try XCTUnwrap(snippet.attribute(.foregroundColor, at: r.location, effectiveRange: nil) as? NSColor)
            return ThemeColor.hex(c)
        }
        XCTAssertEqual(try colour(of: "function"), mocha.tokens["keyword"])
        XCTAssertEqual(try colour(of: "'/users'"), mocha.tokens["string"])
        XCTAssertNotEqual(mocha.tokens["keyword"], mocha.tokens["string"])

        // Changing the theme re-colours the snippet.
        var other = mocha; other.tokens["keyword"] = "#123456"
        preview.theme = other
        let r = (preview.snippet.string as NSString).range(of: "function")
        XCTAssertEqual(ThemeColor.hex(preview.snippet.attribute(.foregroundColor, at: r.location, effectiveRange: nil) as! NSColor), "#123456")
    }

    /// Renders the editor for duplicates of Catppuccin Mocha and Latte; writes PNGs to `MOKA_SNAPSHOT_DIR` when set.
    func testThemeEditorSnapshot() throws {
        for id in ["catppuccin-mocha", "catppuccin-latte"] {
            let copy = try store.duplicate(XCTUnwrap(registry.theme(id: id)), name: "\(id) copy")
            let m = editor(for: copy)
            let host = NSHostingView(rootView: ThemeEditorView(model: m, onDone: {}))
            host.frame = NSRect(x: 0, y: 0, width: 830, height: 560)
            let appearance = NSAppearance(named: copy.isDark ? .darkAqua : .aqua)
            let w = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.appearance = appearance
            w.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 1000)
            if let out = ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] {
                try png.write(to: URL(fileURLWithPath: out).appendingPathComponent("theme-editor-\(id).png"))
            }
            w.close()
        }
    }
}
