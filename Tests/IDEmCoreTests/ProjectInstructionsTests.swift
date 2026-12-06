import XCTest
@testable import IDEmCore

final class ProjectInstructionsTests: XCTestCase {
    // MARK: Native instruction files

    func testClaudeReadsAgentsMdOnlyWithoutClaudeMd() {
        let n = NativeInstructions.builtIn(for: "claude")
        XCTAssertEqual(n.native(present: ["CLAUDE.md", "AGENTS.md"]), ["CLAUDE.md"])
        XCTAssertEqual(n.native(present: ["AGENTS.md"]), ["AGENTS.md"])
    }

    func testUnknownProfileReadsNothingNatively() {
        XCTAssertEqual(NativeInstructions.builtIn(for: "xal").native(present: ["AGENTS.md"]), [])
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
        let f = try SteeringFile.parse(path: ".idem/steering/a.md", text: "Use Pest.")
        XCTAssertEqual(f.inclusion, .always)
        XCTAssertEqual(f.body, "Use Pest.")
    }

    func testSteeringFileMatchWithListAndDescription() throws {
        let text = "---\ninclusion: fileMatch\nfileMatchPattern: [\"app/Models/**\", \"database/**\"]\ndescription: Models\n---\nBody"
        let f = try SteeringFile.parse(path: ".idem/steering/m.md", text: text)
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
}
