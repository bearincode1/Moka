import XCTest
import AppKit
@testable import MokaApp
import MokaCore

/// Replace in Project: what each match becomes, and writing it without touching anything else in the file.
final class ProjectReplaceTests: XCTestCase {
    private var dir = ""
    override func setUpWithError() throws {
        let made = NSTemporaryDirectory() + "moka-replace-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        dir = canonicalPath(made)
    }
    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    private func write(_ name: String, _ bytes: Data) throws -> String {
        let p = dir + "/" + name
        try bytes.write(to: URL(fileURLWithPath: p))
        return p
    }
    private func matches(_ query: String, regex: Bool = false, caseSensitive: Bool = true) async -> [ResultLine] {
        await ProjectSearch.run(query: query, root: dir, caseSensitive: caseSensitive, regex: regex, excluded: [], all: true).lines
    }
    private func changes(_ lines: [ResultLine], _ rule: ProjectReplace.Rule) -> [ProjectReplace.Change] {
        lines.compactMap { l in rule.newText(for: l).map { .init(match: l, newText: $0) } }
    }

    func testWhatAMatchBecomes() {
        func line(_ text: String, _ match: String) -> ResultLine {
            let r = (text as NSString).range(of: match)
            return ResultLine(path: "/a", line: 0, column: r.location, length: r.length, text: text)
        }
        let plain = ProjectReplace.Rule(query: "a.b", replacement: #"$1\n"#, caseSensitive: true, regex: false)
        XCTAssertEqual(plain.newText(for: line("x a.b y", "a.b")), #"$1\n"#, "a plain replacement is written as it is")
        let swap = ProjectReplace.Rule(query: #"(\w+)::(\w+)"#, replacement: #"$2(${1})\t$user \$1 $0"#, caseSensitive: true, regex: true)
        XCTAssertEqual(swap.newText(for: line("é Cart::total;", "Cart::total")), "total(Cart)\t$user $1 Cart::total")
        XCTAssertNil(swap.newText(for: line("é Cart::total;", "Cart::tot")), "not the match the expression finds here")
        let empty = ProjectReplace.Rule(query: "(a)|(b)", replacement: "[$2]", caseSensitive: true, regex: true)
        XCTAssertEqual(empty.newText(for: line("a", "a")), "[]", "a group that took no part is empty")
        let lines = ProjectReplace.Rule(query: "A", replacement: #"x\ny"#, caseSensitive: false, regex: true)
        XCTAssertEqual(lines.newText(for: line("a", "a")), "x\ny")
        XCTAssertNil(ProjectReplace.Rule(query: "(", replacement: "", caseSensitive: true, regex: true).newText(for: line("(", "(")))
    }

    func testOnlyTheMatchesChange() async throws {
        let bytes = Data("\u{FEFF}<?php // año\r\n$old = old(1) + old(2); // ñ old\r\nlast old".utf8)
        let p = try write("a.php", bytes)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: p)
        let found = await matches("old")
        XCTAssertEqual(found.count, 5)
        let rule = ProjectReplace.Rule(query: "old", replacement: "newer", caseSensitive: true, regex: false)
        let outcome = ProjectReplace.write(changes(found.filter { $0.column != 1 }, rule), to: p)
        XCTAssertEqual(outcome.replaced, 4)
        XCTAssertEqual(outcome.skipped.count, 0)
        let after = try Data(contentsOf: URL(fileURLWithPath: p))
        XCTAssertEqual(after, Data("\u{FEFF}<?php // año\r\n$old = newer(1) + newer(2); // ñ newer\r\nlast newer".utf8))
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: p))[.posixPermissions] as? Int, 0o755)
        XCTAssertEqual(outcome.record, .init(path: p, before: bytes, after: after))
    }

    func testANewLineFollowsTheFile() async throws {
        let p = try write("a.txt", Data("a, b\r\nc, d\n".utf8))
        let rule = ProjectReplace.Rule(query: ", ", replacement: #",\n"#, caseSensitive: true, regex: true)
        _ = ProjectReplace.write(changes(await matches(", ", regex: true), rule), to: p)
        XCTAssertEqual(try String(contentsOfFile: p, encoding: .utf8), "a,\r\nb\r\nc,\nd\n")
    }

    func testAChangedLineIsLeftAlone() async throws {
        let p = try write("a.txt", Data("old one\nold two\n".utf8))
        let found = await matches("old")
        try "old one\nolder two\n".write(toFile: p, atomically: true, encoding: .utf8)
        let rule = ProjectReplace.Rule(query: "old", replacement: "new", caseSensitive: true, regex: false)
        let outcome = ProjectReplace.write(changes(found, rule), to: p)
        XCTAssertEqual(outcome.replaced, 1)
        XCTAssertEqual(outcome.skipped.map(\.line), [1])
        XCTAssertEqual(try String(contentsOfFile: p, encoding: .utf8), "new one\nolder two\n")
        try FileManager.default.removeItem(atPath: p)
        let gone = ProjectReplace.write(changes(found, rule), to: p)
        XCTAssertEqual([gone.replaced, gone.skipped.count], [0, 2])
        XCTAssertNil(gone.record)
        XCTAssertFalse(FileManager.default.fileExists(atPath: p), "a file that went is not made again")
    }

    func testAnotherEncodingKeepsItsBytes() async throws {
        let latin = Data([0x2F, 0x2F, 0x20, 0xF1, 0x0A]) + Data("old\n".utf8)   // "// ñ" in Latin-1
        let p = try write("a.php", latin)
        let found = await matches("old")
        XCTAssertEqual(found.count, 1)
        let foreign = ProjectReplace.write(changes(found, .init(query: "old", replacement: "año", caseSensitive: true, regex: false)), to: p)
        XCTAssertEqual([foreign.replaced, foreign.skipped.count], [0, 1], "UTF-8 in it would be two wrong letters")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: p)), latin)
        _ = ProjectReplace.write(changes(found, .init(query: "old", replacement: "new", caseSensitive: true, regex: false)), to: p)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: p)), latin.prefix(5) + Data("new\n".utf8))
    }

    func testUndoOnlyWhereNothingElseChanged() async throws {
        let a = try write("a.txt", Data("old\n".utf8)), b = try write("b.txt", Data("old\n".utf8))
        let found = await matches("old")
        let rule = ProjectReplace.Rule(query: "old", replacement: "new", caseSensitive: true, regex: false)
        let records = [a, b].compactMap { p in ProjectReplace.write(changes(found.filter { $0.path == p }, rule), to: p).record }
        XCTAssertEqual(records.count, 2)
        try "new, and more\n".write(toFile: b, atomically: true, encoding: .utf8)
        XCTAssertTrue(ProjectReplace.undo(records[0]))
        XCTAssertFalse(ProjectReplace.undo(records[1]))
        XCTAssertEqual(try String(contentsOfFile: a, encoding: .utf8), "old\n")
        XCTAssertEqual(try String(contentsOfFile: b, encoding: .utf8), "new, and more\n")
    }

    /// The list for replacing has every match: a file with more than Find shows would be left half done.
    func testTheListForReplacingIsWhole() async throws {
        _ = try write("many.txt", Data(String(repeating: "old\n", count: 450).utf8))
        let all = await ProjectSearch.run(query: "old", root: dir, caseSensitive: true, regex: false, excluded: [], all: true)
        XCTAssertEqual(all.lines.count, 450)
        XCTAssertFalse(all.isCut)
        _ = try write("more.txt", Data(String(repeating: "old\n", count: 6000).utf8))
        let cut = await ProjectSearch.run(query: "old", root: dir, caseSensitive: true, regex: false, excluded: [], all: true)
        XCTAssertEqual(cut.lines.count, 5000)
        XCTAssertTrue(cut.isCut)
    }

    /// Minified, a file is one line with thousands of matches. Those the line was not listed with are left alone.
    func testManyMatchesInOneLongLine() {
        let word = "\"old\": \"é\", ", line = String(repeating: word, count: 3000), length = (word as NSString).length
        let changes = (0..<3000).map { i in
            ProjectReplace.Change(match: ResultLine(path: "/p/a.json", line: 0, column: i * length + 1, length: 3, text: i == 1 ? line + " " : line), newText: "new")
        }
        let outcome = ProjectReplace.apply(changes, to: Data((line + "\n").utf8), path: "/p/a.json")
        XCTAssertEqual(outcome.replaced, 2999)
        XCTAssertEqual(outcome.skipped.map(\.column), [length + 1])
        let new = word.replacingOccurrences(of: "old", with: "new")
        XCTAssertEqual(outcome.record?.after, Data((new + word + String(repeating: new, count: 2998) + "\n").utf8))
    }
}
