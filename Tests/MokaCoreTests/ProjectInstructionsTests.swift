import XCTest
@testable import MokaCore

final class ProjectInstructionsTests: XCTestCase {
    // MARK: Native instruction files

    func testClaudeReadsAgentsMdOnlyWithoutClaudeMd() {
        let n = NativeInstructions.builtIn(for: "claude")
        XCTAssertEqual(n.native(present: ["CLAUDE.md", "AGENTS.md"]), ["CLAUDE.md"])
        XCTAssertEqual(n.native(present: ["AGENTS.md"]), ["AGENTS.md"])
    }

    func testUnknownProfileReadsNothingNatively() {
        XCTAssertEqual(NativeInstructions.builtIn(for: "unknown-agent").native(present: ["AGENTS.md"]), [])
    }

    func testEditedNativeListWins() {
        var p = AgentProfile.builtIns.first { $0.id == "codex" }!
        p.nativeInstructions = NativeInstructions(files: ["TEAM.md"], fallback: [])
        XCTAssertEqual(p.effectiveNativeInstructions.files, ["TEAM.md"])
    }

    func testOldProfileJSONDecodesWithBuiltInDefault() throws {
        let json = #"{"id":"codex","name":"Codex","icon":"t","command":"npx","args":[],"env":{},"installHint":""}"#
        let p = try JSONDecoder().decode(AgentProfile.self, from: Data(json.utf8))
        XCTAssertNil(p.nativeInstructions)
        XCTAssertEqual(p.effectiveNativeInstructions.files, ["AGENTS.md"])
    }

    func testProjectInstructionsDefaultsOnForOldProjectJSON() throws {
        let s = try JSONDecoder().decode(ProjectSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(s.projectInstructions)
        XCTAssertTrue(ProjectSettings().projectInstructions)
    }

    // MARK: Steering files

    func testSteeringWithoutFrontMatterIsAlways() throws {
        let f = try SteeringFile.parse(path: ".moka/steering/a.md", text: "Use Pest.")
        XCTAssertEqual(f.inclusion, .always)
        XCTAssertEqual(f.body, "Use Pest.")
    }

    func testSteeringFileMatchWithListAndDescription() throws {
        let text = "---\ninclusion: fileMatch\nfileMatchPattern: [\"app/Models/**\", \"database/**\"]\ndescription: Models\n---\nBody"
        let f = try SteeringFile.parse(path: ".moka/steering/m.md", text: text)
        XCTAssertEqual(f.inclusion, .fileMatch(["app/Models/**", "database/**"]))
        XCTAssertEqual(f.description, "Models")
        XCTAssertEqual(f.body, "Body")
    }

    func testSteeringCRLFAndBOMParse() throws {
        let text = "\u{FEFF}---\r\ninclusion: fileMatch\r\nfileMatchPattern: \"src/**\"\r\n---\r\nBody\r\n"
        XCTAssertEqual(try SteeringFile.parse(path: "x.md", text: text).inclusion, .fileMatch(["src/**"]))
    }

    func testSteeringRejectsUnknownInclusionFileMatchWithoutPatternAndUnterminatedFrontMatter() {
        XCTAssertThrowsError(try SteeringFile.parse(path: "x.md", text: "---\ninclusion: manual\n---\nB"))
        XCTAssertThrowsError(try SteeringFile.parse(path: "x.md", text: "---\ninclusion: fileMatch\n---\nB"))
        XCTAssertThrowsError(try SteeringFile.parse(path: "x.md", text: "---\ninclusion: always\nBody"))
    }

    // MARK: Glob

    func testGlob() {
        XCTAssertTrue(Glob.matches("app/Models/**", "app/Models/User.php"))
        XCTAssertTrue(Glob.matches("app/Models/**", "app/Models/Sub/Post.php"))
        XCTAssertFalse(Glob.matches("app/Models/*", "app/Models/Sub/Post.php"))
        XCTAssertTrue(Glob.matches("**/*.ts", "src/api/x.ts"))
        XCTAssertTrue(Glob.matches("src/?.ts", "src/a.ts"))
        XCTAssertFalse(Glob.matches("src/**", "srcx/a.ts"))
    }

    // MARK: Scan and block

    private var root = ""

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("pi-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: root) }

    private func write(_ rel: String, _ text: String) {
        let url = URL(fileURLWithPath: root).appendingPathComponent(rel)
        try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func block(_ profileID: String, context: [String] = []) -> InjectedInstructions? {
        ProjectInstructions.block(ProjectInstructions.scan(root: root), native: .builtIn(for: profileID), contextPaths: context)
    }

    func testScanFromFilesMatchesScanOfARoot() throws {
        let files = ["AGENTS.md": "Use Pest.", "GEMINI.md": "Gemini rules.",
                     ".moka/steering/api.md": "---\ninclusion: fileMatch\nfileMatchPattern: \"app/Http/**\"\n---\nCheck the tenant.",
                     ".moka/steering/always.md": "Be kind.", ".moka/steering/notes.txt": "ignored",
                     ".moka/steering/broken.md": "---\ninclusion: sometimes\n---\nx", "README.md": "not an instruction file"]
        for (path, text) in files { write(path, text) }
        XCTAssertEqual(ProjectInstructions.scan(files: files), ProjectInstructions.scan(root: root))
        let scan = ProjectInstructions.scan(files: files)
        XCTAssertEqual(scan.bridged.map(\.path), ["AGENTS.md", "GEMINI.md"])
        XCTAssertEqual(scan.steering.map(\.path), [".moka/steering/always.md", ".moka/steering/api.md"])
        XCTAssertEqual(scan.warnings.count, 1)
    }

    func testShimClaudeMdImportingAgentsMdInjectsNothingForClaude() throws {
        write("CLAUDE.md", "@AGENTS.md\n"); write("AGENTS.md", "Use Pest.")
        XCTAssertNil(block("claude"))
    }

    func testCodexGetsClaudeMdWhenOnlyClaudeMdExists() throws {
        write("CLAUDE.md", "Use Pest.")
        let b = try XCTUnwrap(block("codex"))
        XCTAssertEqual(b.files, ["CLAUDE.md"])
        XCTAssertTrue(b.text.hasPrefix("<project-instructions source=\"Moka\">\nThese are this project's instructions. Follow them."))
        XCTAssertTrue(b.text.contains("## CLAUDE.md\nUse Pest."))
        XCTAssertTrue(b.text.hasSuffix("</project-instructions>"))
    }

    func testClaudeGetsDifferentAgentsMdAlongsideItsClaudeMd() throws {
        write("CLAUDE.md", "A"); write("AGENTS.md", "B")
        XCTAssertEqual(block("claude")?.files, ["AGENTS.md"])
    }

    func testIdenticalContentIsNotInjectedTwice() throws {
        write("AGENTS.md", "Same\n"); write("GEMINI.md", "Same")
        XCTAssertEqual(block("unknown-agent")?.files, ["AGENTS.md"])
    }

    func testPlainLinkStillInjects() throws {
        write("CLAUDE.md", "See [AGENTS.md](./AGENTS.md)"); write("AGENTS.md", "B")
        XCTAssertEqual(block("claude")?.files, ["AGENTS.md"])
    }

    func testOrderAlwaysThenMatchedThenPointers() throws {
        write("AGENTS.md", "root")
        write(".moka/steering/b-always.md", "always")
        write(".moka/steering/a-models.md", "---\ninclusion: fileMatch\nfileMatchPattern: \"app/Models/**\"\ndescription: Models\n---\nmodels")
        write(".moka/steering/c-api.md", "---\ninclusion: fileMatch\nfileMatchPattern: \"routes/**\"\n---\napi")
        let b = try XCTUnwrap(block("unknown-agent", context: ["app/Models/User.php"]))
        XCTAssertEqual(b.files, ["AGENTS.md", ".moka/steering/b-always.md", ".moka/steering/a-models.md"])
        XCTAssertTrue(b.text.contains("Rules for specific files (read the file before working on matching files):\n- `routes/**` → .moka/steering/c-api.md"))
        XCTAssertFalse(b.text.contains("\napi"))
    }

    func testOversizedFileBecomesPointerAndBlockStaysUnderCap() throws {
        write("AGENTS.md", String(repeating: "x", count: 40_000)); write(".moka/steering/s.md", "small")
        let b = try XCTUnwrap(block("unknown-agent"))
        XCTAssertLessThanOrEqual(b.text.utf8.count, ProjectInstructions.cap)
        XCTAssertEqual(b.files, [".moka/steering/s.md"])
        XCTAssertTrue(b.text.contains("AGENTS.md — not included: too long, read it if relevant"))
    }

    func testInvalidSteeringFileIsAWarningNotAnError() throws {
        write(".moka/steering/bad.md", "---\ninclusion: manual\n---\nB")
        let scan = ProjectInstructions.scan(root: root)
        XCTAssertTrue(scan.steering.isEmpty)
        XCTAssertEqual(scan.warnings.count, 1); XCTAssertTrue(scan.warnings[0].contains("bad.md"))
    }

    func testEmptyRootGivesNoBlock() { XCTAssertNil(block("unknown-agent")) }

    // MARK: Review fixes

    func testSpecFrontMatterExampleWithTrailingCommentsParses() throws {
        let text = """
        ---
        inclusion: fileMatch          # always (default) | fileMatch
        fileMatchPattern: "app/Models/**"   # string or list of globs, required for fileMatch
        description: Eloquent model conventions   # optional, used in the pointer line
        ---
        Models live in app/Models …
        """
        let f = try SteeringFile.parse(path: "m.md", text: text)
        XCTAssertEqual(f.inclusion, .fileMatch(["app/Models/**"]))
        XCTAssertEqual(f.description, "Eloquent model conventions")
        XCTAssertEqual(try SteeringFile.parse(path: "h.md", text: "---\ndescription: \"Use # for ids\"\n---\nB").description,
                       "Use # for ids", "a # inside quotes is not a comment")
    }

    func testBlockStylePatternListParses() throws {
        let text = "---\ninclusion: fileMatch\nfileMatchPattern:\n  - \"app/**\"\n  - 'database/**'\n---\nB"
        XCTAssertEqual(try SteeringFile.parse(path: "x.md", text: text).inclusion, .fileMatch(["app/**", "database/**"]))
    }

    func testShimClaudeMdIsNotInjectedIntoAgentsThatReadAgentsMd() throws {
        write("CLAUDE.md", "@AGENTS.md\n"); write("AGENTS.md", "Use Pest.")
        XCTAssertNil(block("codex"), "Codex reads AGENTS.md; CLAUDE.md only points at it")
        XCTAssertEqual(block("unknown-agent")?.files, ["AGENTS.md"])
        write("CLAUDE.md", "@AGENTS.md\n\nAlso run Pint.")
        XCTAssertEqual(block("codex")?.files, ["CLAUDE.md"], "a shim with its own content still goes")
    }
}
