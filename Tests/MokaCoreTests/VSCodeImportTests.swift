import XCTest
import AppKit
@testable import MokaCore

final class VSCodeImportTests: XCTestCase {
    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")!)
    }
    private func parse(_ json: String, file: String = "x.json") throws -> ImportResult {
        try VSCodeThemeImport.parse(data: Data(json.utf8), fileName: file)
    }

    func testStripsCommentsAndTrailingCommas() throws {
        let src = """
        { // c1
          "url": "https://x.y/a\\"//b", /* block "q" */
          "a": [1, 2,],
          "b": "/* not a comment */",
        }
        """
        let obj = try JSONSerialization.jsonObject(with: Data(VSCodeThemeImport.stripJSONC(src).utf8)) as! [String: Any]
        XCTAssertEqual(obj["url"] as? String, "https://x.y/a\"//b")
        XCTAssertEqual(obj["a"] as? [Int], [1, 2])
        XCTAssertEqual(obj["b"] as? String, "/* not a comment */")
    }

    func testMapsDraculaLikeFixture() throws {
        let r = try VSCodeThemeImport.parse(data: fixture("dracula-like"), fileName: "dracula-like.json")
        let t = r.theme
        XCTAssertEqual(t.id, "dracula-like"); XCTAssertEqual(t.name, "Dracula Like")
        XCTAssertTrue(t.isDark); XCTAssertEqual(t.source, "vscode:Dracula Like")
        XCTAssertFalse(t.style.islands); XCTAssertEqual(t.style.material, "none")
        XCTAssertEqual(t.chrome["panel"], "#21222C"); XCTAssertEqual(t.chrome["editor"], "#282A36")
        XCTAssertEqual(t.chrome["border"], "#191A21"); XCTAssertEqual(t.chrome["accent"], "#6272A4")
        XCTAssertEqual(t.chrome["selected"], "#44475A"); XCTAssertEqual(t.chrome["treeSelection"], "#44475A")
        XCTAssertEqual(t.chrome["secondaryText"], "#9AA0B8")
        XCTAssertNotNil(t.chrome["hover"].flatMap(ThemeColor.parse))
        XCTAssertEqual(t.tokens["keyword"], "#FF79C6"); XCTAssertEqual(t.tokens["string"], "#F1FA8C")
        XCTAssertEqual(t.tokens["number"], "#BD93F9"); XCTAssertEqual(t.tokens["comment"], "#6272A4")
        XCTAssertEqual(t.tokens["function"], "#50FA7B"); XCTAssertEqual(t.tokens["type"], "#8BE9FD")
        XCTAssertEqual(t.editor["errorColor"], "#FF5555")
        XCTAssertEqual(t.editor["selection"], "#44475A")
        XCTAssertEqual(t.editor["currentLine"], "#44475A75")   // alpha kept where supported
        XCTAssertEqual(t.tokens["operator"], "#FF79C6")   // `keyword` is the longest scope matching keyword.operator
        XCTAssertEqual(r.mappedTokens, 7)
        XCTAssertEqual(r.derivedTokens, 10)
        XCTAssertNotNil(t.style.windowBackground)
    }

    func testNoTokenColorsStillComplete() throws {
        let r = try parse(##"{"name":"Bare","colors":{"editor.background":"#FFFFFF"}}"##)
        XCTAssertFalse(r.theme.isDark)
        XCTAssertEqual(r.mappedTokens, 0)
        for k in ThemeDerivation.tokenKeys { XCTAssertNotNil(r.theme.tokens[k].flatMap(ThemeColor.parse), k) }
        for k in ThemeDerivation.chromeKeys { XCTAssertNotNil(r.theme.chrome[k].flatMap(ThemeColor.parse), k) }
        for k in ThemeDerivation.editorKeys { XCTAssertNotNil(r.theme.editor[k].flatMap(ThemeColor.parse), k) }
    }

    func testIdFallsBackToFileName() throws {
        XCTAssertEqual(try parse("{}", file: "My Theme.json").theme.id, "my-theme")
    }

    func testColourForms() throws {
        let r = try parse("""
        {"name":"C","type":"dark","colors":{"editor.background":"#101010","editor.foreground":"#FFF",
         "sideBar.background":"red","focusBorder":"#0F8","list.hoverBackground":"#FFFFFF1A"},
         "tokenColors":[{"scope":"string","settings":{"foreground":"#E0A05080"}},
                        {"scope":"comment","settings":{"foreground":"#ABC8"}}]}
        """)
        let t = r.theme
        XCTAssertEqual(t.editor["foreground"], "#FFFFFF")
        XCTAssertEqual(t.chrome["accent"], "#00FF88")
        XCTAssertNotEqual(t.chrome["panel"], "red")
        XCTAssertNotNil(t.chrome["panel"].flatMap(ThemeColor.parse))
        XCTAssertTrue(r.adjustments.contains { $0.contains("red") })
        XCTAssertEqual(t.chrome["hover"]?.count, 7)   // flattened over the editor background
        XCTAssertTrue(r.adjustments.contains { $0.contains("alpha") })
        XCTAssertEqual(t.tokens["string"], "#E0A050")
        XCTAssertEqual(t.tokens["comment"]?.count, 7)
    }

    func testScopeStringAndArrayForms() throws {
        let r = try parse("""
        {"name":"S","type":"dark","colors":{"editor.background":"#000000","editor.foreground":"#FFFFFF"},
         "tokenColors":[{"scope":"keyword, storage","settings":{"foreground":"#FF0000"}},
                        {"scope":["string"],"settings":{"foreground":"#00FF00"}},
                        {"scope":["entity.name.tag"],"settings":{"foreground":"#5599FF"}}]}
        """)
        XCTAssertEqual(r.theme.tokens["keyword"], "#FF0000")
        XCTAssertEqual(r.theme.tokens["string"], "#00FF00")
        XCTAssertEqual(r.theme.tokens["tag"], "#5599FF")
    }

    func testMostSpecificScopeWins() throws {
        let r = try parse("""
        {"name":"M","type":"dark","colors":{"editor.background":"#000000","editor.foreground":"#FFFFFF"},
         "tokenColors":[{"scope":"keyword.operator","settings":{"foreground":"#00FFFF"}},
                        {"scope":"keyword","settings":{"foreground":"#FF00FF"}}]}
        """)
        XCTAssertEqual(r.theme.tokens["operator"], "#00FFFF")   // longer scope beats the later, shorter one
        XCTAssertEqual(r.theme.tokens["keyword"], "#FF00FF")
        let r2 = try parse("""
        {"name":"M","type":"dark","colors":{"editor.background":"#000000","editor.foreground":"#FFFFFF"},
         "tokenColors":[{"scope":"string","settings":{"foreground":"#00FF00"}},
                        {"scope":"string","settings":{"foreground":"#FFFF00"}}]}
        """)
        XCTAssertEqual(r2.theme.tokens["string"], "#FFFF00")   // equal length: later wins
    }

    func testLowContrastTokenIsNudgedAndReported() throws {
        let r = try VSCodeThemeImport.parse(data: fixture("low-contrast"), fileName: "low-contrast.json")
        let bg = ThemeColor.parse(r.theme.editor["background"]!)!
        XCTAssertGreaterThanOrEqual(Contrast.ratio(ThemeColor.parse(r.theme.tokens["comment"]!)!, bg), 3.0)
        XCTAssertEqual(r.theme.tokens["string"], "#98C379")
        XCTAssertTrue(r.adjustments.contains { $0.contains("comment") })
        XCTAssertFalse(r.adjustments.contains { $0.contains("string") })
    }

    func testIncludeIsReportedNotFollowed() throws {
        let r = try parse(##"{"name":"I","include":"./base.json","colors":{"editor.background":"#000000"}}"##)
        XCTAssertTrue(r.adjustments.contains { $0.contains("include") })
        XCTAssertNotNil(r.theme.tokens["keyword"])
    }

    func testHostileInputNeverCrashes() throws {
        for s in ["[]", "42", "null", #""str""#, "{", "", #"{"colors":[],"tokenColors":{}}"#,
                  #"{"name":5,"type":[],"colors":{"editor.background":7},"tokenColors":[1,"x",{"scope":5,"settings":3},{"scope":[1,null],"settings":{"foreground":9}}]}"#] {
            _ = try? parse(s)
        }
        XCTAssertThrowsError(try parse("[]"))
        XCTAssertThrowsError(try parse("{"))
        _ = try parse(#"{"colors":[],"tokenColors":{}}"#)
        let deep = String(repeating: "[", count: 100_000) + String(repeating: "]", count: 100_000)
        XCTAssertThrowsError(try parse(deep))
        XCTAssertThrowsError(try VSCodeThemeImport.parse(data: Data(count: 6 * 1024 * 1024), fileName: "big.json"))
    }

    func testStoreImportWritesSlugFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("imp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let reg = ThemeRegistry()
        let store = ThemeStore(directory: dir, registry: reg)
        let src = dir.deletingLastPathComponent().appendingPathComponent("src-\(UUID().uuidString).json")
        try fixture("dracula-like").write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }
        let r = try store.importVSCode(url: src)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("dracula-like.json").path))
        XCTAssertEqual(r.theme.id, "dracula-like")
        XCTAssertNotNil(reg.theme(id: "dracula-like"))
    }
}
