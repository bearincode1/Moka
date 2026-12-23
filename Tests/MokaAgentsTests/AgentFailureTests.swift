import XCTest
@testable import MokaAgents

/// Reading why a turn failed from what the agents really send.
final class AgentFailureTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-12-23T07:00:00Z")!

    private func failure(_ code: Int, _ message: String, _ data: Any? = nil) -> AgentFailure {
        AgentFailure(JSONRPCError(code: code, message: message, data: data), now: now)
    }

    func testTheDetailOfAnInternalErrorIsShown() {
        XCTAssertEqual(failure(-32603, "Internal error", ["details": "stream disconnected before completion"]).message,
                       "stream disconnected before completion")
        XCTAssertEqual(failure(-32603, "Internal error", "model not supported").message, "model not supported")
        XCTAssertEqual(failure(-32603, "Internal error", ["message": "bad gateway"]).message, "bad gateway")
        XCTAssertEqual(failure(-32603, "Internal error", ["error": ["message": "bad gateway"]]).message, "bad gateway")
        XCTAssertEqual(failure(-32603, "Internal error").message, "Internal error", "nothing better to say")
        XCTAssertEqual(failure(-32603, "Internal error: the disk is full").message, "the disk is full")
    }

    func testAMessageThatSaysMoreThanItsDetailStays() {
        XCTAssertEqual(failure(-32602, "Unknown model x", ["details": "invalid params"]).message, "Unknown model x")
    }

    func testAUsedUpQuotaSaysWhenItResets() {
        let f = failure(-32003, "You've hit your 5-hour limit · resets 9:30am (Europe/Berlin)",
                        ["poolId": "plan", "meterId": "five_hour", "resetsAt": "2026-12-23T08:30:00.000Z"])
        XCTAssertEqual(f.kind, .usageLimit)
        XCTAssertEqual(f.resetsAt, ISO8601DateFormatter().date(from: "2026-12-23T08:30:00Z"))
    }

    func testAnOlderAdapterReportsTheQuotaAsAnInternalError() {
        let reset = now.addingTimeInterval(3600)
        let f = failure(-32603, "Internal error: You've hit your 5-hour limit",
                        ["errorKind": "rate_limit", "rateLimit": ["status": "rejected", "resetsAt": reset.timeIntervalSince1970]])
        XCTAssertEqual(f.kind, .usageLimit)
        XCTAssertEqual(f.resetsAt, reset)
        XCTAssertEqual(f.message, "You've hit your 5-hour limit")
    }

    func testTheResetTimeIsReadFromTheTextWhenNothingElseHasIt() {
        // 07:00 UTC is 08:00 in Berlin.
        let morning = failure(-32603, "Internal error: You've hit your 5-hour limit · resets 9:30am (Europe/Berlin)")
        XCTAssertEqual(morning.kind, .usageLimit)
        XCTAssertEqual(morning.resetsAt, ISO8601DateFormatter().date(from: "2026-12-23T08:30:00Z"))
        let evening = failure(-32603, "You've hit your 5-hour limit · resets 8:10pm (Europe/Berlin)")
        XCTAssertEqual(evening.resetsAt, ISO8601DateFormatter().date(from: "2026-12-23T19:10:00Z"))
        let tomorrow = failure(-32603, "You've hit your 5-hour limit · resets 3am (Europe/Berlin)")
        XCTAssertEqual(tomorrow.resetsAt, ISO8601DateFormatter().date(from: "2026-12-24T02:00:00Z"), "3am is past: the next one")
    }

    func testALimitWithADateHasNoGuessedTime() {
        let f = failure(-32603, "You've hit your weekly limit · resets Dec 27 at 9am (Europe/Berlin)")
        XCTAssertEqual(f.kind, .usageLimit)
        XCTAssertNil(f.resetsAt, "9am today would be wrong")
    }

    func testAPassingProblemIsTransient() {
        for (message, data) in [("Internal error", ["errorKind": "overloaded"] as Any?),
                                ("Internal error", ["errorKind": "rate_limit"]),
                                ("Internal error", ["errorKind": "server_error"]),
                                ("Internal error", ["details": "stream disconnected before completion"]),
                                ("API Error: 529 Overloaded", nil),
                                ("The socket connection was closed unexpectedly.", nil),
                                ("stream timed out: no provider event for 300s", nil),
                                ("fetch failed: ECONNRESET", nil),
                                // The process that had it may be on its way out.
                                ("Invalid request: This Codex session is in use by another Codex client", nil)] {
            XCTAssertEqual(failure(-32603, message, data).kind, .transient, message)
        }
    }

    func testWhatTryingAgainCannotFixIsNotTransient() {
        XCTAssertEqual(failure(-32000, "Authentication required").kind, .signIn)
        XCTAssertEqual(failure(-32603, "Internal error", ["errorKind": "authentication_failed"]).kind, .signIn)
        XCTAssertEqual(failure(-32603, "Internal error").kind, .other)
        XCTAssertTrue(failure(-32603, "Internal error").isUnexplained, "one more try tells a hiccup from a fault")
        XCTAssertFalse(failure(-32603, "Internal error", ["details": "model not supported"]).isUnexplained)
        XCTAssertEqual(failure(-32000, "agent exited").kind, .other)
        XCTAssertEqual(failure(-32603, "Prompt is too long: 1529 tokens over the limit").kind, .other)
    }
}
