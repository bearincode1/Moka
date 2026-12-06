import XCTest
@testable import IDEmAgents

final class XalJSONLTests: XCTestCase {
    func testParsesAssistantToolAndTerminalEvents() throws {
        XCTAssertEqual(try XalJSONLParser.parseLine(#"{"type":"assistant_message","text":"Hello"}"#), .assistantMessage("Hello"))
        XCTAssertEqual(try XalJSONLParser.parseLine(#"{"type":"tool_started","callId":"c1","tool":"read","title":"Read file","readOnly":true}"#),
                       .toolStarted(callID: "c1", tool: "read", title: "Read file", readOnly: true))
        XCTAssertEqual(try XalJSONLParser.parseLine(#"{"type":"tool_finished","callId":"c1","tool":"read","title":"Read file","output":"contents","readOnly":true}"#),
                       .toolFinished(callID: "c1", tool: "read", title: "Read file", output: "contents", readOnly: true))
        XCTAssertEqual(try XalJSONLParser.parseLine(#"{"type":"turn_ended"}"#), .turnEnded(usage: nil, context: nil))
        XCTAssertEqual(try XalJSONLParser.parseLine(#"{"type":"turn_failed","message":"provider unavailable"}"#),
                       .turnFailed("provider unavailable", usage: nil, context: nil))
    }

    func testIgnoresUnknownEventAndRejectsMalformedJson() throws {
        XCTAssertEqual(try XalJSONLParser.parseLine(#"{"type":"future_event","extra":1}"#), .ignored)
        XCTAssertThrowsError(try XalJSONLParser.parseLine("{broken"))
        XCTAssertThrowsError(try XalJSONLParser.parseLine(#"{"text":"missing type"}"#))
    }

    func testTurnEndCarriesTheTurnsOwnCountsAndTheContextWindow() throws {
        let usage = ["totalInputTokens": 120, "cacheReadInputTokens": 80, "cacheWriteInputTokens": 0, "outputTokens": 15]
        let line = #"{"type":"turn_ended","usage":{"totalInputTokens":120,"cacheReadInputTokens":80,"cacheWriteInputTokens":0,"outputTokens":15},"context":"#
            + String(data: try JSONSerialization.data(withJSONObject: usage), encoding: .utf8)! + "}"
        XCTAssertEqual(try XalJSONLParser.parseLine(line),
                       .turnEnded(usage: TokenUsage(input: 120, output: 15, cachedInput: 80),
                                  context: ContextUsage(used: 135, size: nil)))
        // A report without the total falls back to the two cache counts.
        XCTAssertEqual(try XalJSONLParser.parseLine(#"{"type":"turn_ended","usage":{"cacheReadInputTokens":40,"cacheWriteInputTokens":10,"outputTokens":5}}"#),
                       .turnEnded(usage: TokenUsage(input: 50, output: 5, cachedInput: 40), context: nil))
        // Nothing usable in it: no counts rather than zeros.
        XCTAssertEqual(try XalJSONLParser.parseLine(#"{"type":"turn_ended","usage":{"requests":2}}"#),
                       .turnEnded(usage: nil, context: nil))
    }

    func testFailedTurnStillCarriesWhatItReported() throws {
        XCTAssertEqual(try XalJSONLParser.parseLine(#"{"type":"turn_failed","message":"boom","usage":{"totalInputTokens":60,"cacheReadInputTokens":20,"outputTokens":5}}"#),
                       .turnFailed("boom", usage: TokenUsage(input: 60, output: 5, cachedInput: 20), context: nil))
    }

    func testCountsThatCannotBeSummedRejectTheReportInsteadOfTrapping() throws {
        // Both counts fit in Int; their sum does not, and summing them must not take the app down.
        let huge = #"{"totalInputTokens":9223372036854775807,"outputTokens":9223372036854775807}"#
        XCTAssertEqual(try XalJSONLParser.parseLine(#"{"type":"turn_ended","usage":"# + huge + #","context":"# + huge + "}"),
                       .turnEnded(usage: nil, context: nil))
        XCTAssertEqual(try XalJSONLParser.parseLine(#"{"type":"turn_failed","message":"boom","usage":{"totalInputTokens":-120,"outputTokens":15}}"#),
                       .turnFailed("boom", usage: nil, context: nil))
        // A fraction is not a count, and costs nothing to the counts beside it.
        XCTAssertEqual(try XalJSONLParser.parseLine(#"{"type":"turn_ended","usage":{"totalInputTokens":120,"outputTokens":15,"cacheHitRate":0.5}}"#),
                       .turnEnded(usage: TokenUsage(input: 120, output: 15, cachedInput: 0), context: nil))
    }
}
