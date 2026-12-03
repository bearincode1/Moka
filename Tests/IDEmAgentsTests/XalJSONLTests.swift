import XCTest
@testable import IDEmAgents

final class XalJSONLTests: XCTestCase {
    func testParsesAssistantToolAndTerminalEvents() throws {
        XCTAssertEqual(try XalJSONLParser.parseLine(#"{"type":"assistant_message","text":"Hello"}"#), .assistantMessage("Hello"))
        XCTAssertEqual(try XalJSONLParser.parseLine(#"{"type":"tool_started","callId":"c1","tool":"read","title":"Read file","readOnly":true}"#),
                       .toolStarted(callID: "c1", tool: "read", title: "Read file", readOnly: true))
        XCTAssertEqual(try XalJSONLParser.parseLine(#"{"type":"tool_finished","callId":"c1","tool":"read","title":"Read file","output":"contents","readOnly":true}"#),
                       .toolFinished(callID: "c1", tool: "read", title: "Read file", output: "contents", readOnly: true))
        XCTAssertEqual(try XalJSONLParser.parseLine(#"{"type":"turn_ended"}"#), .turnEnded)
        XCTAssertEqual(try XalJSONLParser.parseLine(#"{"type":"turn_failed","message":"provider unavailable"}"#), .turnFailed("provider unavailable"))
    }

    func testIgnoresUnknownEventAndRejectsMalformedJson() throws {
        XCTAssertEqual(try XalJSONLParser.parseLine(#"{"type":"future_event","extra":1}"#), .ignored)
        XCTAssertThrowsError(try XalJSONLParser.parseLine("{broken"))
        XCTAssertThrowsError(try XalJSONLParser.parseLine(#"{"text":"missing type"}"#))
    }
}
