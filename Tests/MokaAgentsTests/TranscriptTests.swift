import XCTest
@testable import MokaAgents

final class TranscriptTests: XCTestCase {
    func testChunksCoalesce() {
        var t = Transcript()
        for _ in 0..<5000 { t.apply(.agentMessage("ab")) }
        XCTAssertEqual(t.items.count, 1)
        guard case .agent(_, let text) = t.items[0] else { return XCTFail() }
        XCTAssertEqual(text.count, 10000)
        t.addUser("hi", attachments: [])
        t.apply(.agentMessage("x"))
        XCTAssertEqual(t.items.count, 3)
    }

    func testToolUpdatePatches() {
        var t = Transcript()
        t.apply(.toolCall(ToolCallInfo(id: "t1", title: "Run", kind: .execute, status: .pending)))
        t.apply(.toolCallUpdate(id: "t1", patch: ["status": "completed",
            "content": [["type": "content", "content": ["type": "text", "text": "out"]]]]))
        XCTAssertEqual(t.items.count, 1)
        guard case .tool(let info) = t.items[0] else { return XCTFail() }
        XCTAssertEqual(info.status, .completed)
        XCTAssertEqual(info.text, "out")
        XCTAssertEqual(info.title, "Run")
        XCTAssertEqual(t.items[0].id, "t1")
    }

    func testUpdateBeforeCallMerges() {
        var t = Transcript()
        t.apply(.toolCallUpdate(id: "t1", patch: ["toolCallId": "t1", "status": "completed"]))
        t.apply(.toolCall(ToolCallInfo(id: "t1", title: "Run", kind: .execute, status: .pending)))
        XCTAssertEqual(t.items.count, 1)
        guard case .tool(let info) = t.items[0] else { return XCTFail() }
        XCTAssertEqual(info.title, "Run")
        XCTAssertEqual(info.kind, .execute)
        XCTAssertEqual(info.status, .completed)
    }

    func testChunkStress() {
        var t = Transcript()
        let chunk = String(repeating: "x", count: 50)
        let start = Date()
        for _ in 0..<20000 { t.apply(.agentMessage(chunk)) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        XCTAssertEqual(t.items.count, 1)
    }

    func testPlanReplaced() {
        var t = Transcript()
        t.apply(.plan([("a", "pending")]))
        t.apply(.agentMessage("x"))
        t.apply(.plan([("a", "completed"), ("b", "pending")]))
        XCTAssertEqual(t.items.count, 2)
        guard case .plan(_, let e) = t.items[0] else { return XCTFail("plan should keep its slot") }
        XCTAssertEqual(e.count, 2)
    }

    func testStatusTable() {
        XCTAssertEqual(nextStatus(.idle, .promptSent, hasChanges: false), .working)
        XCTAssertEqual(nextStatus(.working, .permissionAsked, hasChanges: false), .needsApproval)
        XCTAssertEqual(nextStatus(.needsApproval, .permissionAnswered, hasChanges: false), .working)
        for r in [StopReason.end_turn, .max_tokens, .max_turn_requests, .cancelled] {
            XCTAssertEqual(nextStatus(.working, .turnEnded(r), hasChanges: true), .doneUnreviewed)
            XCTAssertEqual(nextStatus(.working, .turnEnded(r), hasChanges: false), .idle)
        }
        XCTAssertEqual(nextStatus(.working, .turnEnded(.refusal), hasChanges: true), .idle)
        for s in [SessionStatus.working, .needsApproval, .starting] {
            XCTAssertEqual(nextStatus(s, .processExited, hasChanges: false), .failed)
        }
        XCTAssertEqual(nextStatus(.idle, .processExited, hasChanges: false), .idle)
        XCTAssertEqual(nextStatus(.done, .processExited, hasChanges: false), .done)
        XCTAssertEqual(nextStatus(.doneUnreviewed, .reviewed, hasChanges: true), .idle)
        XCTAssertEqual(nextStatus(.working, .reviewed, hasChanges: true), .working)
        XCTAssertEqual(nextStatus(.idle, .markedDone, hasChanges: false), .done)
    }

    private func kinds(_ t: Transcript) -> [String] {
        t.items.map {
            switch $0 {
            case .user(_, let x, let a): return "user:\(x):\(a)"
            case .agent(_, let x): return "agent:\(x)"
            case .thought(_, let x): return "thought:\(x)"
            case .tool(let i): return "tool:\(i.id):\(i.status):\(i.text)"
            case .plan(_, let e): return "plan:\(e.map { "\($0.content)/\($0.status)" })"
            case .permission(let id, let r, let a): return "perm:\(id):\(r.options.count):\(a ?? "nil")"
            case .error(_, let x): return "error:\(x)"
            case .instructions(_, let x, let f): return "instructions:\(x):\(f)"
            }
        }
    }

    func testEventsRoundTrip() throws {
        let permID = UUID()
        let events: [TranscriptEvent] = [
            .user(text: "do it", attachments: ["a.swift"]),
            .update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Hel"]]),
            .update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "lo "]]),
            .update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "wörld\n\"q\""]]),
            .update(["sessionUpdate": "tool_call", "toolCallId": "c1", "title": "Edit", "kind": "edit", "status": "pending"]),
            .update(["sessionUpdate": "tool_call_update", "toolCallId": "c1", "status": "completed"]),
            .update(["sessionUpdate": "plan", "entries": [["content": "step", "status": "pending"]]]),
            .permission(id: permID, params: ["toolCall": ["toolCallId": "c2", "title": "Run"],
                "options": [["optionId": "o1", "name": "Allow", "kind": "allow_once"]]]),
            .answer(id: permID, option: "o1"),
            .error(text: "boom"),
        ]
        var a = Transcript()
        for e in events { a.apply(e) }
        var b = Transcript()
        for e in events {
            let line = e.data()
            XCTAssertFalse(line.contains(0x0A))
            b.apply(try XCTUnwrap(TranscriptEvent(line: line)))
        }
        XCTAssertEqual(a.items.count, 6)
        XCTAssertEqual(kinds(a), kinds(b))
        XCTAssertTrue(kinds(a)[4].hasSuffix(":o1"))
        XCTAssertEqual(a.items[4].id, permID.uuidString)
        XCTAssertNil(TranscriptEvent(line: Data("garbage".utf8)))
    }

    func testInstructionsEventRoundTrips() {
        let e = TranscriptEvent.instructions(text: "T", files: ["AGENTS.md"])
        guard case .instructions(let t, let f)? = TranscriptEvent(line: e.data()) else { return XCTFail() }
        XCTAssertEqual(t, "T"); XCTAssertEqual(f, ["AGENTS.md"])
        var tr = Transcript()
        tr.apply(e)
        guard case .instructions(_, let text, let files)? = tr.items.first else { return XCTFail() }
        XCTAssertEqual(text, "T"); XCTAssertEqual(files, ["AGENTS.md"])
    }
}
