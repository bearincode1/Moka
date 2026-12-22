import XCTest
import AppKit
import MokaCore
@testable import MokaAgents

/// An agent's questions with options (ACP form elicitations): parsing, the answers sent back, and the session's status.
@MainActor
final class AgentQuestionTests: XCTestCase {
    private var root = ""
    private var managers: [SessionManager] = []

    override func setUp() async throws {
        root = canonicalPath(NSTemporaryDirectory() + "q-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root + "/proj", withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.com"],
                     ["config", "commit.gpgsign", "false"], ["commit", "--allow-empty", "-m", "init"]] {
            _ = try await Shell.output("git", args, cwd: root + "/proj")
        }
    }

    override func tearDown() async throws {
        for m in managers { m.shutdown() }
        managers = []
        try? await Task.sleep(nanoseconds: 300_000_000)
        try? FileManager.default.removeItem(atPath: root)
    }

    private func manager(_ scenario: String) throws -> SessionManager {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        let p = AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env", args: ["python3", path, scenario])
        let m = SessionManager(projectRoot: root + "/proj", store: SessionStore(directory: URL(fileURLWithPath: root + "/store")),
                               settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [p])
        managers.append(m)
        return m
    }

    private func status(_ m: SessionManager, _ id: UUID) -> SessionStatus? { m.sessions.first { $0.id == id }?.status }

    private func waitFor(_ what: String, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(15)
        while !cond() {
            if Date() > end { XCTFail("timeout waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    private func question(_ m: SessionManager, _ id: UUID) -> (id: UUID, form: QuestionForm, outcome: QuestionOutcome?)? {
        for case .question(let q, let form, let outcome) in m.transcript(id).items { return (q, form, outcome) }
        return nil
    }

    // MARK: Parsing

    private let claudeSingle: [String: Any] = [
        "mode": "form", "message": "Which database?",
        "requestedSchema": ["type": "object", "properties": [
            "question_0": ["type": "string", "title": "Database", "oneOf": [
                ["const": "MySQL", "title": "MySQL", "description": "What you use today",
                 "_meta": ["_claude/askUserQuestionOption": ["preview": "SELECT 1"]]],
                ["const": "Postgres", "title": "Postgres"]]],
            "question_0_custom": ["type": "string", "title": "Other"]]]]

    func testClaudeSingleQuestion() throws {
        let form = try XCTUnwrap(QuestionForm(params: claudeSingle))
        XCTAssertNil(form.message, "the message is the question itself")
        XCTAssertEqual(form.questions.count, 1, "the custom-answer field belongs to its question")
        let q = form.questions[0]
        XCTAssertEqual(q.text, "Which database?")
        XCTAssertEqual(q.header, "Database")
        XCTAssertEqual(q.kind, .single)
        XCTAssertTrue(q.allowsOwnAnswer)
        XCTAssertEqual(q.options.map(\.label), ["MySQL", "Postgres"])
        XCTAssertEqual(q.options[0].detail, "What you use today")
        XCTAssertEqual(q.options[0].preview, "SELECT 1")
    }

    func testClaudeSeveralQuestionsKeepTheirOrder() throws {
        var props: [String: Any] = [:]
        for i in 0..<12 {
            props["question_\(i)"] = ["type": "array", "title": "H\(i)", "description": "Q\(i)?", "items": ["anyOf": [["const": "a", "title": "A"]]]]
            props["question_\(i)_custom"] = ["type": "string"]
        }
        let form = try XCTUnwrap(QuestionForm(params: ["message": "Please answer the following questions.",
                                                      "requestedSchema": ["type": "object", "properties": props]]))
        XCTAssertEqual(form.questions.map(\.text), (0..<12).map { "Q\($0)?" })
        XCTAssertEqual(Set(form.questions.map(\.kind)), [.multiple])
    }

    private let codex: [String: Any] = [
        "mode": "form", "message": "Codex needs your input to continue.",
        "requestedSchema": ["type": "object", "required": ["db"], "properties": [
            "db": ["type": "string", "title": "Which database?", "description": "Database", "_meta": ["codex": ["isOther": true, "isSecret": false]],
                   "oneOf": [["const": "MySQL", "title": "MySQL"],
                             ["const": "None of the above", "title": "None of the above"]]],
            "db_note": ["type": "string", "title": "Additional answer or note",
                        "_meta": ["codex": ["questionId": "db", "role": "user_note", "isSecret": false]]]]]]

    func testCodexQuestionFoldsItsNoteAndOtherOption() throws {
        let form = try XCTUnwrap(QuestionForm(params: codex))
        let q = try XCTUnwrap(form.questions.first)
        XCTAssertEqual(form.questions.count, 1)
        XCTAssertEqual(q.text, "Which database?")
        XCTAssertEqual(q.header, "Database")
        XCTAssertEqual(q.options.map(\.label), ["MySQL"], "Other… stands for Codex's own none-of-the-above")
        XCTAssertTrue(q.allowsOwnAnswer)
        XCTAssertEqual(form.content([FormAnswer(text: "SQLite")]) as NSDictionary?,
                       ["db": "None of the above", "db_note": "SQLite"])
    }

    func testFormFromAnMCPServer() throws {
        let form = try XCTUnwrap(QuestionForm(params: ["message": "Deploy settings", "requestedSchema": [
            "type": "object", "required": ["env", "count"], "properties": [
                "env": ["type": "string", "title": "Environment", "enum": ["dev", "prod"], "enumNames": ["Development", "Production"]],
                "count": ["type": "integer", "title": "Replicas"], "dry": ["type": "boolean", "title": "Dry run"]]]]))
        XCTAssertEqual(form.message, "Deploy settings")
        let i = Dictionary(uniqueKeysWithValues: form.questions.enumerated().map { ($1.key, $0) })
        XCTAssertEqual(form.questions[i["env"]!].options.map(\.label), ["Development", "Production"])
        XCTAssertFalse(form.questions[i["env"]!].allowsOwnAnswer)
        var a = form.questions.map { _ in FormAnswer() }
        XCTAssertNil(form.content(a), "required questions are open")
        a[i["env"]!].picks = ["prod"]
        a[i["count"]!].text = "many"
        XCTAssertNil(form.content(a), "not a number")
        a[i["count"]!].text = "3"
        a[i["dry"]!].picks = ["true"]
        XCTAssertEqual(form.content(a) as NSDictionary?, ["env": "prod", "count": 3, "dry": true])
    }

    func testClaudeAnswers() throws {
        let form = try XCTUnwrap(QuestionForm(params: claudeSingle))
        XCTAssertNil(form.content([FormAnswer()]), "nothing to send: Skip says that")
        XCTAssertEqual(form.content([FormAnswer(picks: ["MySQL"])]) as NSDictionary?, ["question_0": "MySQL"])
        XCTAssertEqual(form.content([FormAnswer(text: " SQLite ")]) as NSDictionary?, ["question_0_custom": "SQLite"])
    }

    func testUnusableRequestsAreRefused() {
        XCTAssertNil(QuestionForm(params: ["mode": "url", "message": "x", "url": "https://example.com"]))
        XCTAssertNil(QuestionForm(params: ["mode": "form", "message": "x"]))
        XCTAssertNil(QuestionForm(params: ["message": "x", "requestedSchema": ["type": "object", "properties": ["a": ["type": "object"]]]]))
    }

    // MARK: Transcript

    func testQuestionSurvivesReloadAndHidesSecrets() throws {
        var params = codex
        var schema = params["requestedSchema"] as! [String: Any]
        schema["properties"] = ["token": ["type": "string", "title": "Token?", "_meta": ["codex": ["isSecret": true]]]]
        schema["required"] = ["token"]
        params["requestedSchema"] = schema
        let form = try XCTUnwrap(QuestionForm(params: params))
        XCTAssertTrue(form.questions[0].secret)
        XCTAssertEqual(form.summary([FormAnswer(text: "hunter2")]), ["Hidden"])
        let id = UUID()
        var t = Transcript()
        for e in [TranscriptEvent.question(id: id, params: params), .questionAnswer(id: id, .answered(["Hidden"]))] {
            t.apply(try XCTUnwrap(TranscriptEvent(line: e.data())))
        }
        guard case .question(id, let read, .answered(["Hidden"]))? = t.items.first else { return XCTFail("\(t.items)") }
        XCTAssertEqual(read, form)
    }

    // MARK: Sessions

    func testAnsweringAQuestion() async throws {
        let m = try manager("question")
        let id = try await m.start(title: "ask", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("question") { status(m, id) == .asking }
        XCTAssertEqual(m.counts.needsUser, 1)
        XCTAssertEqual(SessionFormat.statusText(.asking), "Needs input")
        let q = try XCTUnwrap(question(m, id))
        m.answerQuestion(id, question: q.id, [FormAnswer(picks: ["MySQL"])])
        try await waitFor("turn end") { status(m, id) == .idle }
        XCTAssertEqual(m.lastAgentReply(id), #"got {"action": "accept", "content": {"question_0": "MySQL"}}"#)
        XCTAssertEqual(question(m, id)?.outcome, .answered(["MySQL"]))
    }

    func testSkippingAQuestionDeclinesIt() async throws {
        let m = try manager("question")
        let id = try await m.start(title: "ask", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("question") { status(m, id) == .asking }
        m.answerQuestion(id, question: try XCTUnwrap(question(m, id)).id, nil)
        try await waitFor("turn end") { status(m, id) == .idle }
        XCTAssertEqual(m.lastAgentReply(id), #"got {"action": "decline"}"#)
        XCTAssertEqual(question(m, id)?.outcome, .skipped)
    }

    func testStoppingCancelsTheQuestion() async throws {
        let m = try manager("question")
        let id = try await m.start(title: "ask", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("question") { status(m, id) == .asking }
        m.cancel(id)
        try await waitFor("turn end") { status(m, id) == .idle }
        XCTAssertEqual(question(m, id)?.outcome, .cancelled)
    }

    func testAQuestionTheAgentWithdrawsCloses() async throws {
        let m = try manager("question-withdrawn")
        let id = try await m.start(title: "ask", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("question") { status(m, id) == .asking }
        try await waitFor("withdrawn") { question(m, id)?.outcome == .cancelled }
        XCTAssertEqual(status(m, id), .working, "the agent goes on with its turn")
        let wt = try XCTUnwrap(m.sessions.first?.worktreePath)
        try Data().write(to: URL(fileURLWithPath: wt + "/.release"))
    }

    /// Codex asks without holding its turn. Once the turn is over the answer goes as a message, so that Moka follows
    /// the turn it starts, and the agent's own request closes without an answer.
    func testAQuestionThatOutlivesItsTurnIsAnsweredWithAMessage() async throws {
        let m = try manager("question-late")
        let id = try await m.start(title: "ask", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("turn end") { status(m, id) == .needsInput }
        let q = try XCTUnwrap(question(m, id))
        XCTAssertNil(q.outcome, "still open")
        m.answerQuestion(id, question: q.id, [FormAnswer(picks: ["MySQL"])])
        XCTAssertEqual(question(m, id)?.outcome, .answered(["MySQL"]))
        try await waitFor("second turn") { m.lastAgentReply(id)?.contains("|") == true && status(m, id)?.isActive == false }
        XCTAssertEqual(m.lastAgentReply(id), "error | > Which database?\n\nMySQL")
    }

    func testSkippingAQuestionThatOutlivedItsTurnStartsNothing() async throws {
        let m = try manager("question-late")
        let id = try await m.start(title: "ask", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("turn end") { status(m, id) == .needsInput }
        m.answerQuestion(id, question: try XCTUnwrap(question(m, id)).id, nil)
        XCTAssertEqual(question(m, id)?.outcome, .skipped)
        XCTAssertEqual(status(m, id), .idle)
        XCTAssertEqual(m.lastAgentReply(id), "I asked.")
    }

    func testAMessageInsteadOfAnAnswerClosesTheQuestion() async throws {
        let m = try manager("question-late")
        let id = try await m.start(title: "ask", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("turn end") { status(m, id) == .needsInput }
        await m.send(id, prompt: "never mind", attachments: [])
        XCTAssertEqual(question(m, id)?.outcome, .cancelled)
        try await waitFor("second turn") { m.lastAgentReply(id) == "error | never mind" && status(m, id) == .idle }
    }

    func testWorkflowAndReadOnlySessionsAreNotAsked() async throws {
        let m = try manager("question")
        let a = try await m.start(title: "ro", prompt: "go", attachments: [], profileID: "fake", readOnly: true)
        try await waitFor("read-only end") { m.lastAgentReply(a) == "no forms" }
        let b = try await m.start(title: "wf", prompt: "go", attachments: [], profileID: "fake", origin: .workflow)
        try await waitFor("workflow end") { m.lastAgentReply(b) == "no forms" }
    }

    // MARK: Card

    private func texts(_ v: NSView) -> [String] {
        ([v] + v.subviews).dropFirst().flatMap(texts) + [(v as? NSTextField)?.stringValue, (v as? TextBlock)?.stringValue].compactMap { $0 }
    }

    /// A mouse click anywhere on an option's row, its text included, picks it, and Send answer sends it.
    func testClickingAnOptionAndSend() throws {
        let form = try XCTUnwrap(QuestionForm(params: claudeSingle))
        var sent: [FormAnswer]?
        let context = TranscriptContext(font: .systemFont(ofSize: 13), codeFont: .monospacedSystemFont(ofSize: 12, weight: .regular),
                                        worktree: "", queuedUserIDs: [], onOpenFile: { _, _ in }, onAnswer: { _, _ in },
                                        onAnswerQuestion: { _, a in sent = a })
        let v = TranscriptView(context: { context })
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        defer { w.close() }
        w.contentView = v
        v.update([.question(id: UUID(), form: form, outcome: nil)], forceBottom: true, running: true)
        for _ in 0..<4 { v.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        func all<T: NSView>(_ type: T.Type, _ v: NSView) -> [T] { (v as? T).map { [$0] } ?? v.subviews.flatMap { all(type, $0) } }
        let rows = all(QuestionOptionRow.self, v)
        XCTAssertEqual(rows.count, 2)
        for row in rows.reversed() {
            let label = try XCTUnwrap(all(NSTextField.self, row).first)
            let at = label.convert(NSPoint(x: 5, y: label.bounds.midY), to: nil)
            // A window off screen drops events, so the view under the pointer gets it directly.
            let hit = try XCTUnwrap(w.contentView?.superview?.hitTest(at))
            hit.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: at, modifierFlags: [], timestamp: 0,
                                                        windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            XCTAssertTrue(row.isChosen)
        }
        XCTAssertFalse(rows[1].isChosen)
        try XCTUnwrap(all(FolioButton.self, v).first { $0.title == "Send Answer" }).performClick(nil)
        XCTAssertEqual(sent, [FormAnswer(picks: ["MySQL"])])
    }

    func testCardSendsThePickedOptionOrTheOwnAnswer() throws {
        let form = try XCTUnwrap(QuestionForm(params: claudeSingle))
        let id = UUID()
        var sent: [[FormAnswer]?] = []
        var context = TranscriptContext(font: .systemFont(ofSize: 13), codeFont: .systemFont(ofSize: 12), worktree: "/w", queuedUserIDs: [],
                                        onOpenFile: { _, _ in }, onAnswer: { _, _ in })
        context.onAnswerQuestion = { q, a in XCTAssertEqual(q, id); sent.append(a) }
        let card = QuestionItemView()
        card.configure(.question(id: id, form: form, outcome: nil), context: context)
        XCTAssertFalse(card.canSend)
        XCTAssertTrue(texts(card).contains("Which database?"))
        card.choose(question: 0, option: 1)
        XCTAssertTrue(card.canSend)
        card.choose(question: 0, option: 0)
        card.send()
        card.type("SQLite", question: 0)
        card.send()
        card.skip()
        XCTAssertEqual(sent, [[FormAnswer(picks: ["MySQL"])], [FormAnswer(text: "SQLite")], nil])
        card.configure(.question(id: id, form: form, outcome: .answered(["MySQL"])), context: context)
        XCTAssertTrue(texts(card).contains("MySQL"))
        XCTAssertFalse(card.canSend)
    }
}
