import XCTest
import AppKit
@testable import MokaCore

final class ThemeStoreTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("themes-\(UUID().uuidString)")
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func make() -> (ThemeRegistry, ThemeStore) {
        let r = ThemeRegistry()
        return (r, ThemeStore(directory: dir, registry: r))
    }
    private func settings(light: String? = nil, dark: String? = nil) -> AppSettings {
        var s = AppSettings()
        if let light { s.lightThemeID = light }
        if let dark { s.darkThemeID = dark }
        return s
    }

    func testUserThemeShadowsBuiltIn() throws {
        let (r, store) = make()
        try store.save(Theme(id: BuiltInThemes.darkID, name: "Mine", isDark: true,
                             editor: ["background": "#101010", "foreground": "#EEEEEE"]))
        XCTAssertEqual(r.theme(id: BuiltInThemes.darkID)?.name, "Mine")
        XCTAssertEqual(r.all.filter { $0.id == BuiltInThemes.darkID }.count, 1)
    }

    func testDeleteRestoresBuiltIn() throws {
        let (r, store) = make()
        try store.save(Theme(id: BuiltInThemes.darkID, name: "Mine", isDark: true))
        try store.delete(id: BuiltInThemes.darkID)
        XCTAssertEqual(r.theme(id: BuiltInThemes.darkID)?.name, "Moka Glass Dark")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    func testCorruptFileIsSkippedAndActiveFallsBack() throws {
        let (r, store) = make()
        try store.save(Theme(id: "custom", name: "Custom", isDark: true, editor: ["background": "#112233", "foreground": "#FFFFFF"]))
        let s = settings(dark: "custom")
        r.apply(settings: s)
        XCTAssertEqual(r.active(dark: true, settings: s).id, "custom")
        XCTAssertEqual(ThemeColor.hex(r.resolvedChrome(dark: true).editor), "#112233")

        for garbage in [Data("{ not json".utf8), Data(), Data("[]".utf8), Data("{\"name\":1}".utf8)] {
            try garbage.write(to: dir.appendingPathComponent("custom.json"))
            store.reload()
            XCTAssertEqual(r.active(dark: true, settings: s).id, BuiltInThemes.darkID)
            XCTAssertEqual(r.resolvedTheme(dark: true).id, BuiltInThemes.darkID)
            XCTAssertEqual(ThemeColor.hex(r.resolvedChrome(dark: true).editor), ThemeColor.hex(BuiltInThemes.glassDark.chromeTheme.editor))
        }
        // deleting the file behaves the same
        try store.save(Theme(id: "custom", name: "Custom", isDark: true))
        try FileManager.default.removeItem(at: dir.appendingPathComponent("custom.json"))
        store.reload()
        XCTAssertEqual(r.resolvedTheme(dark: true).id, BuiltInThemes.darkID)
        // a good sibling is still loaded next to a bad file
        try store.save(Theme(id: "good", name: "Good", isDark: false))
        try Data("garbage".utf8).write(to: dir.appendingPathComponent("bad.json"))
        store.reload()
        XCTAssertEqual(r.userThemes.map(\.id), ["good"])
    }

    func testMissingKeysAreDerived() {
        let t = Theme(id: "min", name: "Min", isDark: true, editor: ["background": "#202030", "foreground": "#DDDDEE"])
        let c = ThemeDerivation.complete(t)
        for k in ["panel", "editor", "border", "hover", "selected", "treeSelection", "accent", "text", "secondaryText"] {
            XCTAssertNotNil(c.chrome[k].flatMap(ThemeColor.parse), "chrome \(k)")
        }
        for k in ["background", "foreground", "gutterBackground", "gutterText", "gutterCurrentText", "currentLine", "selection",
                  "errorColor", "warningColor", "infoColor", "addedColor", "modifiedColor", "deletedColor"] {
            XCTAssertNotNil(c.editor[k].flatMap(ThemeColor.parse), "editor \(k)")
        }
        for k in ["keyword", "type", "function", "variable", "string", "number", "comment", "operator", "tag", "attribute",
                  "punctuation", "constant", "annotation", "escape", "heading", "link", "plain"] {
            XCTAssertEqual(c.tokens[k], "#DDDDEE", "token \(k)")
        }
        XCTAssertEqual(c.chrome["editor"], "#202030")
        XCTAssertEqual(c.chrome["text"], "#DDDDEE")
        XCTAssertEqual(c.editor["gutterBackground"], "#202030")
        // dark: panel is lighter than the editor background
        XCTAssertGreaterThan(Contrast.luminance(ThemeColor.parse(c.chrome["panel"]!)!), Contrast.luminance(ThemeColor.parse("#202030")!))
        XCTAssertNotNil(c.style.windowBackground.flatMap(ThemeColor.parse))
        // supplied keys win; unparsable ones are derived
        var t2 = t; t2.chrome["panel"] = "#ABCDEF"; t2.tokens["keyword"] = "nope"
        let c2 = ThemeDerivation.complete(t2)
        XCTAssertEqual(c2.chrome["panel"], "#ABCDEF")
        XCTAssertEqual(c2.tokens["keyword"], "#DDDDEE")
    }

    func testLightPanelIsDarkerThanEditor() {
        let c = ThemeDerivation.complete(Theme(id: "l", name: "L", isDark: false, editor: ["background": "#FFFFFF", "foreground": "#000000"]))
        XCTAssertLessThan(Contrast.luminance(ThemeColor.parse(c.chrome["panel"]!)!), 1.0)
    }

    func testBackdropContrastFloor() {
        var t = Theme(id: "i", name: "I", isDark: true, chrome: ["panel": "#2B2D30"],
                      editor: ["background": "#1E1F22", "foreground": "#BCBEC4"])
        t.style.islands = true
        t.style.windowBackground = "#2B2D30"
        let c = ThemeDerivation.complete(t)
        let w = ThemeColor.parse(c.style.windowBackground!)!
        XCTAssertGreaterThanOrEqual(Contrast.ratio(w, ThemeColor.parse(c.chrome["panel"]!)!), 1.20)
        XCTAssertGreaterThanOrEqual(Contrast.ratio(w, ThemeColor.parse(c.chrome["editor"]!)!), 1.20)
        // light theme, backdrop equal to editor
        var l = Theme(id: "l", name: "L", isDark: false, editor: ["background": "#FFFFFF", "foreground": "#000000"])
        l.style.windowBackground = "#FFFFFF"
        let lc = ThemeDerivation.complete(l)
        let lw = ThemeColor.parse(lc.style.windowBackground!)!
        XCTAssertGreaterThanOrEqual(Contrast.ratio(lw, ThemeColor.parse(lc.chrome["panel"]!)!), 1.20)
        XCTAssertGreaterThanOrEqual(Contrast.ratio(lw, ThemeColor.parse(lc.chrome["editor"]!)!), 1.20)
        // an adequate backdrop is left alone
        var ok = t; ok.style.windowBackground = "#000000"
        XCTAssertEqual(ThemeDerivation.complete(ok).style.windowBackground, "#000000")
        // derived backdrop (nil) also meets the floor, for built-ins too
        for b in BuiltInThemes.all {
            let d = ThemeDerivation.complete(b)
            let w = ThemeColor.parse(d.style.windowBackground!)!
            XCTAssertGreaterThanOrEqual(Contrast.ratio(w, ThemeColor.parse(d.chrome["panel"]!)!), 1.20, b.id)
            XCTAssertGreaterThanOrEqual(Contrast.ratio(w, ThemeColor.parse(d.chrome["editor"]!)!), 1.20, b.id)
        }
    }

    func testContrastRatio() {
        XCTAssertEqual(Contrast.ratio(.black, .white), 21, accuracy: 0.01)
        XCTAssertEqual(Contrast.ratio(.white, .white), 1, accuracy: 0.001)
    }

    func testDuplicateSlugsAndCollisions() throws {
        let (r, store) = make()
        let base = try XCTUnwrap(r.theme(id: BuiltInThemes.darkID))
        let a = try store.duplicate(base, name: "My Theme!")
        XCTAssertEqual(a.id, "my-theme")
        XCTAssertEqual(a.name, "My Theme!")
        let b = try store.duplicate(base, name: "My Theme")
        XCTAssertEqual(b.id, "my-theme-2")
        let c = try store.duplicate(base, name: "my  theme")
        XCTAssertEqual(c.id, "my-theme-3")
        XCTAssertEqual(try store.duplicate(base, name: "???").id, "theme")
        // colours copied, source cleared, persisted and visible
        XCTAssertEqual(a.chrome, base.chrome)
        XCTAssertNotNil(r.theme(id: "my-theme-3"))
        // a built-in id is a collision too
        XCTAssertEqual(try store.duplicate(base, name: "moka glass dark").id, "moka-glass-dark-2")
    }

    func testUnchangedReloadIsNoOp() throws {
        let (r, store) = make()
        try store.save(Theme(id: "a", name: "A", isDark: true))
        var posts = 0
        let o = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: nil) { _ in posts += 1 }
        defer { NotificationCenter.default.removeObserver(o) }
        let g = r.generation
        store.reload(); store.reload()
        XCTAssertEqual(r.generation, g)
        XCTAssertEqual(posts, 0)
        try Data("{\"id\":\"a\",\"name\":\"A2\",\"isDark\":true}".utf8).write(to: dir.appendingPathComponent("a.json"))
        store.reload()
        XCTAssertEqual(posts, 1)
    }

    func testFileNameIsTheIdentity() throws {
        let (r, store) = make()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{\"id\":\"bar\",\"name\":\"Foo\",\"isDark\":true}".utf8).write(to: dir.appendingPathComponent("foo.json"))
        try Data("{\"id\":\"foo\",\"name\":\"Dup\",\"isDark\":true}".utf8).write(to: dir.appendingPathComponent("zzz.json"))
        try Data("{\"id\":\"h\",\"name\":\"Hidden\"}".utf8).write(to: dir.appendingPathComponent(".hidden.json"))
        store.reload()
        XCTAssertEqual(r.userThemes.map(\.id).sorted(), ["foo", "zzz"])
        XCTAssertNil(r.theme(id: "bar"))
        try store.delete(id: "foo")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("foo.json").path))
        XCTAssertEqual(r.userThemes.map(\.id), ["zzz"])
    }

    func testHandDroppedFilesWithSpacesAndDiacriticsLoad() throws {
        let (r, store) = make()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let body = "{\"id\":\"x\",\"name\":\"N\",\"isDark\":true}"
        try Data(body.utf8).write(to: dir.appendingPathComponent("Catppuccin Mocha.json"))
        try Data(body.utf8).write(to: dir.appendingPathComponent("Tëma.JSON"))
        store.reload()
        XCTAssertEqual(r.userThemes.map(\.id).sorted(), ["catppuccin-mocha", "tema"])
        // save back writes the same file, no second file
        var t = try XCTUnwrap(r.theme(id: "catppuccin-mocha")); t.name = "Renamed"
        try store.save(t)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 2)
        XCTAssertEqual(r.theme(id: "catppuccin-mocha")?.name, "Renamed")
        try store.delete(id: "catppuccin-mocha")
        try store.delete(id: "tema")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        XCTAssertTrue(r.userThemes.isEmpty)
    }

    func testTwoFilesSlugToSameIdKeepsFirst() throws {
        let (r, store) = make()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{\"id\":\"a\",\"name\":\"First\"}".utf8).write(to: dir.appendingPathComponent("My Theme.json"))
        try Data("{\"id\":\"b\",\"name\":\"Second\"}".utf8).write(to: dir.appendingPathComponent("my-theme.json"))
        store.reload()
        XCTAssertEqual(r.userThemes.count, 1)
        XCTAssertEqual(r.userThemes.first?.name, "First")   // "My Theme.json" sorts before "my-theme.json"
    }

    func testIdCannotEscapeDirectory() throws {
        let (_, store) = make()
        for bad in ["../x", "a/b", "", ".hid", "..", "x\\y"] {
            XCTAssertThrowsError(try store.save(Theme(id: bad, name: "x", isDark: true)), bad)
            XCTAssertThrowsError(try store.delete(id: bad), bad)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.deletingLastPathComponent().appendingPathComponent("x.json").path))
    }

    func testSlugFoldsDiacritics() throws {
        let (r, store) = make()
        XCTAssertEqual(try store.duplicate(r.theme(id: BuiltInThemes.darkID)!, name: "Café Noir").id, "cafe-noir")
    }

    func testEditorOnlyThemeDerivesChromeFromItself() {
        let t = Theme(id: "mocha", name: "Mocha", isDark: true, editor: ["background": "#1E1E2E", "foreground": "#CDD6F4"],
                      tokens: ["function": "#89B4FA", "keyword": "#CBA6F7"])
        let c = ThemeDerivation.complete(t)
        XCTAssertEqual(c.chrome["text"], "#CDD6F4")
        XCTAssertEqual(c.chrome["accent"], "#89B4FA")
        var t2 = t; t2.editor["infoColor"] = "#74C7EC"
        XCTAssertEqual(ThemeDerivation.complete(t2).chrome["accent"], "#74C7EC")
        t2.editor["infoColor"] = nil; t2.tokens["function"] = nil
        XCTAssertEqual(ThemeDerivation.complete(t2).chrome["accent"], "#CBA6F7")
        XCTAssertNotEqual(ThemeDerivation.complete(Theme(id: "z", name: "Z", isDark: true)).chrome["accent"], nil)
    }

    func testReloadWithMissingDirectoryIsEmpty() {
        let (r, store) = make()
        store.reload()
        XCTAssertTrue(r.userThemes.isEmpty)
    }

    func testStaleCacheRaceIsNotStored() {
        let r = ThemeRegistry()
        var s = AppSettings(); s.darkThemeID = "late"
        r.apply(settings: s)
        var fired = false
        r._afterComputeHook = { [unowned r] in
            guard !fired else { return }
            fired = true
            r.userThemes = [Theme(id: "late", name: "Late", isDark: true, editor: ["background": "#010203", "foreground": "#FFFFFF"])]
        }
        _ = r.resolvedChrome(dark: true)           // computed against the old state, invalidated mid-flight
        r._afterComputeHook = nil
        XCTAssertEqual(r.resolvedTheme(dark: true).id, "late")
        XCTAssertEqual(ThemeColor.hex(r.resolvedChrome(dark: true).editor), "#010203")
    }
}
