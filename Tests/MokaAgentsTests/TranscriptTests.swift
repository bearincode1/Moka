import XCTest
import AppKit
@testable import MokaAgents

final class TranscriptTests: XCTestCase {
    @MainActor
    func testAppendingACombiningCharacterRerendersTheItem() throws {
        let view = makeTranscriptView()
        let id = UUID()
        view.update([.agent(id: id, text: "e")])
        let item = try XCTUnwrap(firstView(of: AgentItemView.self, in: view))
        view.update([.agent(id: id, text: "e\u{301}")])
        XCTAssertEqual(Array(item.text.stringValue.utf8), [0x65, 0xCC, 0x81])
    }

    @MainActor
    func testUnchangedLargeDiffIsNotReconfigured() throws {
        let view = makeTranscriptView()
        let diff = String(repeating: "a", count: 5_000_000)
        let tool = TranscriptItem.tool(ToolCallInfo(id: "edit", kind: .edit, status: .completed,
                                                   diffs: [(path: "file.txt", oldText: nil, newText: diff)]))
        view.update([tool], running: true)
        let item = try XCTUnwrap(firstView(of: ToolItemView.self, in: view))
        let configured = view.configuredItemCount
        view.update([tool, .agent(id: UUID(), text: "Next chunk")], running: true)
        XCTAssertTrue(firstView(of: ToolItemView.self, in: view) === item)
        XCTAssertEqual(view.configuredItemCount - configured, 1)
        XCTAssertEqual(view.diffLineCountComputations, 1)
    }

    @MainActor
    func testReplacingToolTextWithTheSameByteCountRerendersIt() throws {
        let view = makeTranscriptView()
        var tool = ToolCallInfo(id: "tool", text: "é")
        view.update([.tool(tool)], running: true)
        tool.text = "ab"
        view.update([.tool(tool)], running: true)
        XCTAssertEqual(firstView(of: ToolItemView.self, in: view)?.info?.text, "ab")
    }

    @MainActor
    func testReplacingASameSizeDiffRecountsItsLines() {
        let view = makeTranscriptView()
        var tool = ToolCallInfo(id: "tool", diffs: [(path: "file.txt", oldText: nil, newText: "abc")])
        view.update([.tool(tool)])
        tool.diffs = [(path: "file.txt", oldText: nil, newText: "a\nc")]
        view.update([.tool(tool)])
        XCTAssertEqual(firstView(of: ToolItemView.self, in: view)?.info?.diffs.first?.newText, "a\nc")
        XCTAssertEqual(view.diffLineCountComputations, 2)
    }

    @MainActor
    func testTranscriptRetainsOnlyDisplayedItemsForRedraws() {
        let view = makeTranscriptView()
        view.update((0..<(TranscriptView.maxItems + 10)).map { _ in .agent(id: UUID(), text: "A chunk") })
        XCTAssertEqual(view.retainedItemCount, TranscriptView.maxItems)
    }

    @MainActor
    private func makeTranscriptView() -> TranscriptView {
        TranscriptView {
            TranscriptContext(font: .systemFont(ofSize: 13), codeFont: .systemFont(ofSize: 12),
                              worktree: "", queuedUserIDs: [], onOpenFile: { _, _ in }, onAnswer: { _, _ in })
        }
    }

    @MainActor
    private func firstView<T: NSView>(of type: T.Type, in view: NSView) -> T? {
        (view as? T) ?? view.subviews.lazy.compactMap { self.firstView(of: type, in: $0) }.first
    }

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

    func testNeedsInputIsWaitingNotRunning() {
        // A turn that ended on a question waits for the user, but no turn runs: Stop, Queue and the slot are free.
        XCTAssertTrue(SessionStatus.needsInput.needsUser)
        XCTAssertFalse(SessionStatus.needsInput.isActive)
        XCTAssertTrue(SessionStatus.needsApproval.isActive)
        XCTAssertEqual(nextStatus(.needsInput, .promptSent, hasChanges: false), .working)
        XCTAssertEqual(nextStatus(.needsInput, .processExited, hasChanges: false), .needsInput)
    }

    func testReplyAsksUser() {
        // The screenshot's reply: the question is in the last paragraph, which ends with "say so."
        XCTAssertTrue(replyAsksUser("""
            The main thing to settle is **when a card should leave Brewing**:

            | Option | Trade-off |
            |---|---|
            | **A** | No bouncing |

            Which option do you want, and do the names work? Correct anything I got wrong, or say so.
            """))
        XCTAssertTrue(replyAsksUser("Should I go ahead?"))
        XCTAssertTrue(replyAsksUser("Want me to add tests too?**\n"))
        XCTAssertTrue(replyAsksUser("Which one do you prefer — A or B?\n\nLet me know."), "a short sign-off after the question")
        XCTAssertFalse(replyAsksUser("Done. All tests pass."))
        XCTAssertFalse(replyAsksUser("Why did it fail? The cache was stale.\n\nFixed it and all tests pass now, nothing else to do here."))
        XCTAssertFalse(replyAsksUser("Fetched `https://x.test/a?b=1` and saved it."), "a ? inside inline code or a URL")
        XCTAssertFalse(replyAsksUser("Here is the query:\n\n```sql\nSELECT * FROM t WHERE a = ?\n```"), "ends in a code block")
        XCTAssertFalse(replyAsksUser(""))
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
            case .question(_, let f, let o): return "question:\(f.questions.count):\(String(describing: o))"
            case .error(_, let x): return "error:\(x)"
            case .note(_, let x): return "note:\(x)"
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
            .note(text: "Trying again."),
        ]
        var a = Transcript()
        for e in events { a.apply(e) }
        var b = Transcript()
        for e in events {
            let line = e.data()
            XCTAssertFalse(line.contains(0x0A))
            b.apply(try XCTUnwrap(TranscriptEvent(line: line)))
        }
        XCTAssertEqual(a.items.count, 7)
        XCTAssertEqual(kinds(a), kinds(b))
        XCTAssertTrue(kinds(a)[4].hasSuffix(":o1"))
        XCTAssertEqual(a.items[4].id, permID.uuidString)
        XCTAssertNil(TranscriptEvent(line: Data("garbage".utf8)))
    }

    /// A long transcript is parsed in pieces on several cores: same items, in the same order, as line by line; a line cut
    /// short by a crash is left out.
    func testALongTranscriptFileReadsInOrder() {
        var file = Data()
        for i in 0..<3000 {
            let id = "call-\(i % 700)"
            let events: [TranscriptEvent] = [
                .user(text: "prompt \(i)", attachments: []),
                .update(["sessionUpdate": i < 700 ? "tool_call" : "tool_call_update", "toolCallId": id, "title": "Edit \(i)", "status": "completed"]),
                .update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "reply \(i)"]]),
            ]
            for e in events { file.append(e.data()); file.append(0x0A) }
            if i == 1500 { file.append(Data("{\"t\":\"upd\n".utf8)) }
        }
        func describe(_ t: Transcript) -> [String] {
            t.items.map { item in
                switch item {
                case .user(_, let text, _): "user \(text)"
                case .agent(_, let text): "agent \(text)"
                case .tool(let info): "tool \(info.id) \(info.title)"
                default: "other"
                }
            }
        }
        var serial = Transcript(), parallel = Transcript()
        for line in file.split(separator: 0x0A) { if let e = TranscriptEvent(line: Data(line)) { serial.apply(e) } }
        for e in TranscriptEvent.events(in: file) { parallel.apply(e) }
        XCTAssertEqual(parallel.items.count, 6700)
        XCTAssertEqual(describe(parallel), describe(serial))
        XCTAssertTrue(describe(parallel).contains("tool call-0 Edit 2800"), "an update reaches the first call with its id")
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
