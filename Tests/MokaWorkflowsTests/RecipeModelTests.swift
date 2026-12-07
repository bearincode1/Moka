import XCTest
@testable import MokaWorkflows

final class RecipeModelTests: XCTestCase {
    func testDecodesEveryNodeTypeWithDefaults() throws {
        let json = """
        {"version":1,"name":"r","inputs":{"task":{"kind":"prompt","required":true}},"steps":[
          {"type":"step","id":"a","role":"coder","prompt":"do {{task}}"},
          {"type":"sequence","id":"s","steps":[{"type":"command","id":"c","run":"make"}]},
          {"type":"parallel","id":"p","branches":[{"type":"review","id":"rv","role":"reviewer"}]},
          {"type":"repeat","id":"l","maxIterations":2,"stopCondition":{"verdict":"approved","of":"a2"},
           "steps":[{"type":"step","id":"a2","role":"r","prompt":"x"}]},
          {"type":"approval","id":"g","artifacts":["req"],"reviseStep":"a"}]}
        """
        let r = try RecipeCoding.decode(Data(json.utf8))
        XCTAssertEqual(r.steps.map(\.typeName), ["step", "sequence", "parallel", "repeat", "approval"])
        guard case .step(let a) = r.steps[0] else { return XCTFail() }
        XCTAssertFalse(a.continueSession); XCTAssertTrue(a.captureOutput); XCTAssertFalse(a.allowQuestions)
        guard case .parallel(let p) = r.steps[2] else { return XCTFail() }
        XCTAssertEqual(p.joinPolicy, .all)
        guard case .loop(let l) = r.steps[3] else { return XCTFail() }
        XCTAssertEqual(l.onMaxIterations, .pause)
        XCTAssertEqual(l.stopCondition, .verdict(.approved, of: "a2"))
        guard case .sequence(let s) = r.steps[1], case .command(let c) = s.steps[0] else { return XCTFail() }
        XCTAssertEqual(c.timeoutSec, 600)
        XCTAssertEqual(r.allNodes.map(\.id), ["a", "s", "c", "p", "rv", "l", "a2", "g"])
    }

    func testRoundTripIsStableAndOmitsDefaults() throws {
        let r = WorkflowRecipe(version: 1, name: "r", description: nil, inputs: [:],
                               steps: [.step(StepNode(id: "a", role: "coder", prompt: "p"))])
        let data = try RecipeCoding.encode(r)
        XCTAssertEqual(try RecipeCoding.decode(data), r)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("continueSession"))
        XCTAssertTrue(text.hasSuffix("\n"))
        XCTAssertEqual(try RecipeCoding.encode(try RecipeCoding.decode(data)), data)
    }

    func testReviewChecksAndLevelRoundTripAndAreOmittedWhenUnset() throws {
        let plain = WorkflowRecipe(version: 1, name: "t", description: nil, inputs: [:],
                                   steps: [.review(ReviewNode(id: "rev", role: "reviewer"))])
        let text = String(decoding: try RecipeCoding.encode(plain), as: UTF8.self)
        XCTAssertFalse(text.contains("checks"), text)
        XCTAssertFalse(text.contains("level"), text)
        let set = WorkflowRecipe(version: 1, name: "t", description: nil, inputs: [:],
                                 steps: [.review(ReviewNode(id: "rev", role: "reviewer", checks: ["tests"], level: .thorough))])
        XCTAssertEqual(try RecipeCoding.decode(try RecipeCoding.encode(set)), set)
        let unknownLevel = #"{"version":1,"name":"t","steps":[{"type":"review","id":"rev","role":"reviewer","level":"pedantic"}]}"#
        guard case .review(let rv) = try RecipeCoding.decode(Data(unknownLevel.utf8)).steps[0] else { return XCTFail() }
        XCTAssertNil(rv.level, "an unknown level falls back to the project's")
    }

    func testUnknownNodeTypeNamesTheNode() {
        let json = #"{"version":1,"name":"r","steps":[{"type":"watch","id":"w"}]}"#
        XCTAssertThrowsError(try RecipeCoding.decode(Data(json.utf8))) { e in
            XCTAssertEqual(e as? RecipeDecodingError, .unknownType("watch", nodeID: "w"))
        }
    }

    func testMissingFieldNamesTheNode() {
        let json = #"{"version":1,"name":"r","steps":[{"type":"step","id":"a","role":"x"}]}"#
        XCTAssertThrowsError(try RecipeCoding.decode(Data(json.utf8))) { e in
            XCTAssertEqual(e as? RecipeDecodingError, .missingField("prompt", nodeID: "a"))
        }
    }

    func testUnsupportedVersionIsRejected() {
        XCTAssertThrowsError(try RecipeCoding.decode(Data(#"{"version":2,"name":"r","steps":[]}"#.utf8))) { e in
            XCTAssertEqual(e as? RecipeDecodingError, .unsupportedVersion(2))
        }
    }

    func testMultipleStopConditionKeysAreRejected() {
        let json = #"{"verdict":"approved","containsText":"x"}"#.data(using: .utf8)!
        XCTAssertThrowsError(try JSONDecoder().decode(StopCondition.self, from: json)) {
            XCTAssertEqual($0 as? RecipeDecodingError, .multipleStopConditions)
        }
    }

    func testFileCheckStopConditionRoundTrips() throws {
        let c = StopCondition.fileCheck(path: "out/s.json", jsonPath: "$.complete", value: .array([.bool(true), .string("yes")]))
        XCTAssertEqual(try JSONDecoder().decode(StopCondition.self, from: JSONEncoder().encode(c)), c)
    }

    func testFindAndAllNodesPreOrder() {
        let inner = WorkflowNode.step(StepNode(id: "in", role: "r", prompt: "p"))
        let seq = WorkflowNode.sequence(SequenceNode(id: "s", steps: [inner]))
        let r = WorkflowRecipe(version: 1, name: "r", description: nil, inputs: [:], steps: [seq])
        XCTAssertEqual(r.node("in"), inner)
        XCTAssertNil(r.node("zz"))
        XCTAssertEqual(seq.allNodes().map(\.id), ["s", "in"])
        XCTAssertEqual(seq.displayTitle, "s")
    }
}
