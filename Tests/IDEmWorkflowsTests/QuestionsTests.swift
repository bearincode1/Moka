import XCTest
import IDEmAgents
@testable import IDEmWorkflows

@MainActor
final class QuestionsTests: XCTestCase {
    private let key = "requirements"
    private let questionsReply = """
        I need to know a few things.

        ## Questions
        1. Which database? — Guess: Postgres
        2. How many coupons per order? — Guess: one
        """

    /// A read-only step that may ask questions and captures requirements.md from its reply.
    private func asking(_ id: String = "requirements", allowQuestions: Bool = true) -> WorkflowNode {
        .step(StepNode(id: id, role: "spec-writer", prompt: "Write the requirements",
                       artifacts: ["requirements": "{{run.dir}}/requirements.md"], allowQuestions: allowQuestions))
    }

    private func artifact(_ runner: WorkflowRunner, _ id: UUID) throws -> String {
        try XCTUnwrap(runner.run(id)?.worktree) + "/.idem/specs/my-run/requirements.md"
    }

    private func answersText(_ first: String, _ second: String) -> String {
        "Answers:\n1. Which database? — \(first)\n2. How many coupons per order? — \(second)\n\nNow do the task."
    }

    /// Launches `asking()` then a planner step, and has the step reply with questions.
    private func atQuestions() async throws -> (WorkflowRunner, FakeSessionHost, WorkflowStore, UUID) {
        let (runner, host, _, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(asking(), step("after", role: "planner"))))
        await settle()
        host.complete(host.starts[0].id, questionsReply); await settle()
        return (runner, host, store, id)
    }

    func testQuestionsPauseRunAndAnswersGoToSameSession() async throws {
        let (runner, host, store, id) = try await atQuestions()
        let s0 = host.starts[0].id
        XCTAssertTrue(host.starts[0].prompt.contains("## Questions"), "the step is offered questions")

        var run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .needsUser(.questions))
        XCTAssertEqual(run.executions[key]?.state, .needsUser)
        XCTAssertEqual(run.executions[key]?.needs, .questions)
        XCTAssertEqual(run.executions[key]?.questions, [
            WorkflowQuestion(text: "Which database?", guess: "Postgres"),
            WorkflowQuestion(text: "How many coupons per order?", guess: "one"),
        ])
        XCTAssertNil(store.output(run: id, key: key), "the questions are not the step's output")
        XCTAssertFalse(FileManager.default.fileExists(atPath: try artifact(runner, id)), "nor its artifact")
        XCTAssertFalse(run.executions[key]?.hasOutput ?? true)
        XCTAssertTrue(runner.walkers.isEmpty, "the walker ends at the questions")
        XCTAssertEqual(WorkflowStyle.statusText(run), "Needs you · requirements has questions")
        XCTAssertTrue(runner.canAnswerQuestions(id, key: key))
        XCTAssertFalse(runner.canAnswerQuestions(id, key: "after"))
        XCTAssertFalse(runner.answerQuestions(id, key: "after", answers: ["x"]))

        XCTAssertTrue(runner.answerQuestions(id, key: key, answers: ["SQLite", "two"]))
        run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .running)
        XCTAssertEqual(run.executions[key]?.questions?.map(\.answer), ["SQLite", "two"])
        XCTAssertFalse(runner.canAnswerQuestions(id, key: key))
        await settle()
        XCTAssertEqual(host.starts.count, 1, "the step's own session gets the answers")
        XCTAssertEqual(host.sends.map(\.id), [s0])
        XCTAssertEqual(host.sends.last?.prompt, answersText("SQLite", "two"))
        XCTAssertEqual(runner.run(id)?.executions[key]?.answersSent, true)
        XCTAssertEqual(runner.run(id)?.executions[key]?.state, .running)

        host.complete(s0, "# Requirements\nVERDICT: APPROVED"); await settle()
        run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions[key]?.state, .done)
        XCTAssertEqual(run.executions[key]?.verdict, .approved)
        XCTAssertEqual(store.output(run: id, key: key), "# Requirements\nVERDICT: APPROVED")
        XCTAssertEqual(try String(contentsOfFile: try artifact(runner, id), encoding: .utf8),
                       "# Requirements\nVERDICT: APPROVED")
        XCTAssertEqual(host.starts.last?.title, "My run · after")
        XCTAssertFalse(runner.answerQuestions(id, key: key, answers: []), "answered once")
        host.complete(host.starts[1].id, "plan"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    func testBestGuessesUsedForEmptyAnswers() async throws {
        let (runner, host, _, id) = try await atQuestions()
        XCTAssertTrue(runner.answerQuestions(id, key: key, answers: [nil, "  \n"]))
        XCTAssertEqual(runner.run(id)?.executions[key]?.questions?.map(\.answer), [nil, nil])
        await settle()
        XCTAssertEqual(host.sends.last?.prompt, answersText("Postgres", "one"))
    }

    func testMissingAnswersUseTheirGuesses() async throws {
        let (runner, host, _, id) = try await atQuestions()
        XCTAssertTrue(runner.answerQuestions(id, key: key, answers: ["SQLite"]))
        await settle()
        XCTAssertEqual(host.sends.last?.prompt, answersText("SQLite", "one"))
    }

    func testOnlyOneQuestionsRound() async throws {
        let (runner, host, store, id) = try await atQuestions()
        let s0 = host.starts[0].id
        runner.answerQuestions(id, key: key, answers: [nil, nil]); await settle()
        let again = "## Questions\n1. Really? — Guess: yes"
        host.complete(s0, again); await settle()
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions[key]?.state, .done, "a second questions reply is the step's output")
        XCTAssertEqual(run.executions[key]?.questions?.count, 2, "the first round's questions are kept")
        XCTAssertEqual(store.output(run: id, key: key), again)
        XCTAssertEqual(try String(contentsOfFile: try artifact(runner, id), encoding: .utf8), again)
        XCTAssertEqual(host.starts.last?.title, "My run · after")
    }

    func testRetryStartsAFreshRound() async throws {
        let (runner, host, _, id) = try await atQuestions()
        let s0 = host.starts[0]
        runner.answerQuestions(id, key: key, answers: [nil, nil]); await settle()
        host.set(s0.id, .failed); await settle()
        XCTAssertEqual(runner.run(id)?.executions[key]?.state, .failed)

        runner.retry(id, key: key); await settle()
        XCTAssertNil(runner.run(id)?.executions[key]?.questions)
        XCTAssertEqual(host.starts.count, 2)
        XCTAssertEqual(host.starts[1].prompt, s0.prompt, "the step runs afresh")
        host.complete(host.starts[1].id, questionsReply); await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.questions), "and may ask again")
        XCTAssertEqual(runner.run(id)?.executions[key]?.answersSent, false)
    }

    func testQuestionsIgnoredWhenNotAllowed() async throws {
        let (runner, host, _, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(asking(allowQuestions: false))))
        await settle()
        XCTAssertFalse(host.starts[0].prompt.contains("## Questions"), "no questions offered")
        host.complete(host.starts[0].id, questionsReply); await settle()
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(run.executions[key]?.state, .done)
        XCTAssertNil(run.executions[key]?.questions)
        XCTAssertEqual(store.output(run: id, key: key), questionsReply)
        XCTAssertTrue(host.sends.isEmpty)
    }

    func testRelaunchWhileWaitingForAnswersKeepsTheQuestions() async throws {
        let (_, host, store, id) = try await atQuestions()
        let s0 = host.starts[0].id

        let relaunched = makeRunner(store: store, host: host)
        var run = try XCTUnwrap(relaunched.run(id))
        XCTAssertEqual(run.status, .paused("Interrupted by quit"))
        XCTAssertEqual(run.executions[key]?.state, .interrupted)
        XCTAssertEqual(run.executions[key]?.needs, .questions, "the marker survives the relaunch")
        XCTAssertEqual(run.executions[key]?.questions?.count, 2)
        XCTAssertFalse(relaunched.answerQuestions(id, key: key, answers: []), "only waiting questions are answered")

        relaunched.resume(id); await settle()
        run = try XCTUnwrap(relaunched.run(id))
        XCTAssertEqual(run.status, .needsUser(.questions))
        XCTAssertEqual(run.executions[key]?.state, .needsUser)
        XCTAssertEqual(host.starts.count, 1, "the step is not run again")
        XCTAssertTrue(host.sends.isEmpty)

        // Stopped while waiting and resumed: the same.
        relaunched.stop(id)
        XCTAssertEqual(relaunched.run(id)?.executions[key]?.state, .cancelled)
        relaunched.resume(id); await settle()
        XCTAssertEqual(relaunched.run(id)?.status, .needsUser(.questions))
        XCTAssertEqual(host.starts.count, 1)

        relaunched.answerQuestions(id, key: key, answers: ["SQLite", nil]); await settle()
        XCTAssertEqual(host.sends.map(\.id), [s0])
        XCTAssertEqual(host.sends.last?.prompt, answersText("SQLite", "one"))
        host.complete(s0, "# Req"); await settle()
        XCTAssertEqual(relaunched.run(id)?.executions[key]?.state, .done)
        XCTAssertEqual(store.output(run: id, key: key), "# Req")
    }

    func testRelaunchAfterAnswersSentReattachesAndCaptures() async throws {
        let (runner, host, store, id) = try await atQuestions()
        let s0 = host.starts[0].id
        runner.answerQuestions(id, key: key, answers: [nil, nil]); await settle()
        XCTAssertEqual(host.sends.count, 1)
        runner.suspend() // the window closed while the session works on the answers

        let relaunched = makeRunner(store: store, host: host)
        XCTAssertEqual(relaunched.run(id)?.executions[key]?.state, .interrupted)
        relaunched.resume(id); await settle()
        XCTAssertEqual(host.sends.count, 1, "still working on it: not sent again")
        XCTAssertEqual(host.starts.count, 1)
        XCTAssertEqual(relaunched.run(id)?.executions[key]?.state, .running)
        host.complete(s0, "# Req"); await settle()
        XCTAssertEqual(relaunched.run(id)?.executions[key]?.state, .done)
        XCTAssertEqual(store.output(run: id, key: key), "# Req")
        XCTAssertEqual(try String(contentsOfFile: try artifact(relaunched, id), encoding: .utf8), "# Req")
        XCTAssertEqual(host.starts.last?.title, "My run · after")
    }

    func testInterruptedAnswerTurnThatEndedIsCaptured() async throws {
        let (runner, host, store, id) = try await atQuestions()
        let s0 = host.starts[0].id
        runner.answerQuestions(id, key: key, answers: [nil, nil]); await settle()
        runner.suspend()
        host.replies[s0] = "# Req" // the turn ended while the app was closed
        host.statuses[s0] = .idle

        let relaunched = makeRunner(store: store, host: host)
        relaunched.resume(id); await settle()
        XCTAssertEqual(host.sends.count, 1)
        XCTAssertEqual(relaunched.run(id)?.executions[key]?.state, .done)
        XCTAssertEqual(store.output(run: id, key: key), "# Req")
    }

    func testAnswersSentAgainWhenAQuitCutTheirTurnShortOrTheyNeverArrived() async throws {
        let (runner, host, store, id) = try await atQuestions()
        let s0 = host.starts[0].id
        runner.answerQuestions(id, key: key, answers: [nil, nil]); await settle()
        XCTAssertEqual(runner.run(id)?.executions[key]?.replyBaseline, questionsReply)
        runner.suspend()
        host.statuses[s0] = .idle // never got the answers: its last reply is still the questions
        let relaunched = makeRunner(store: store, host: host)
        relaunched.resume(id); await settle()
        XCTAssertEqual(host.sends.map(\.id), [s0, s0], "the questions reply is not taken as the answers' turn")

        relaunched.suspend()
        host.statuses[s0] = .idle // the answers' turn was under way at quit
        host.interrupted.insert(s0)
        host.replies[s0] = "# Re"
        let third = makeRunner(store: store, host: host)
        third.resume(id); await settle()
        XCTAssertEqual(host.sends.map(\.id), [s0, s0, s0])
        XCTAssertEqual(host.closed, [])
        host.complete(s0, "# Req"); await settle()
        XCTAssertEqual(store.output(run: id, key: key), "# Req")
    }

    func testAnswersSentAgainAfterStopAndToANewSessionWhenGone() async throws {
        let (runner, host, store, id) = try await atQuestions()
        let s0 = host.starts[0]
        runner.answerQuestions(id, key: key, answers: ["SQLite", nil]); await settle()
        runner.stop(id)
        XCTAssertEqual(host.cancelled, [s0.id])
        XCTAssertEqual(runner.run(id)?.executions[key]?.state, .cancelled)

        runner.resume(id); await settle()
        XCTAssertEqual(host.sends.map(\.id), [s0.id, s0.id], "the cancelled turn is not adopted: the answers go again")
        XCTAssertEqual(host.sends.last?.prompt, answersText("SQLite", "one"))

        // Interrupted, and the session is gone meanwhile: a new session gets the prompt and the answers.
        runner.suspend()
        host.statuses[s0.id] = nil
        let relaunched = makeRunner(store: store, host: host)
        relaunched.resume(id); await settle()
        XCTAssertEqual(host.sends.count, 2)
        XCTAssertEqual(host.starts.count, 2)
        XCTAssertEqual(host.starts[1].prompt, s0.prompt + "\n\n" + answersText("SQLite", "one"))
        XCTAssertEqual(relaunched.run(id)?.executions[key]?.sessionID, host.starts[1].id)
        host.complete(host.starts[1].id, "# Req"); await settle()
        XCTAssertEqual(relaunched.run(id)?.executions[key]?.state, .done)
        XCTAssertEqual(store.output(run: id, key: key), "# Req")
    }

    func testQuestionsInParallelBranchDoNotCancelSibling() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            .parallel(ParallelNode(id: "p", branches: [asking("ask"), step("check", role: "reviewer")])),
            step("after", role: "planner"))))
        await settle()
        let ask = host.starts.first { $0.title == "My run · ask" }!.id
        let check = host.starts.first { $0.title == "My run · check" }!.id
        host.complete(ask, questionsReply); await settle()
        XCTAssertEqual(runner.run(id)?.executions["p/ask"]?.state, .needsUser)
        XCTAssertEqual(runner.run(id)?.executions["p/ask"]?.needs, .questions)
        XCTAssertEqual(runner.run(id)?.executions["p/check"]?.state, .running, "the sibling goes on")
        XCTAssertEqual(runner.run(id)?.status, .running, "the run waits once the other branches settle")
        XCTAssertFalse(runner.canAnswerQuestions(id, key: "p/ask"))
        XCTAssertFalse(runner.answerQuestions(id, key: "p/ask", answers: []), "not while the walker runs")
        XCTAssertTrue(host.cancelled.isEmpty)

        host.complete(check, "ok"); await settle()
        XCTAssertEqual(runner.run(id)?.executions["p/check"]?.state, .done)
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.questions))
        XCTAssertTrue(runner.answerQuestions(id, key: "p/ask", answers: [nil, nil])); await settle()
        XCTAssertEqual(host.sends.map(\.id), [ask])
        host.complete(ask, "# Req"); await settle()
        XCTAssertEqual(runner.run(id)?.executions["p"]?.state, .done)
        XCTAssertEqual(host.starts.last?.title, "My run · after")
    }

    func testQuestionsDetailAnswersOnceTheRunnerTakesThem() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            .parallel(ParallelNode(id: "p", branches: [asking("ask"), step("check", role: "reviewer")])))))
        await settle()
        let ask = host.starts.first { $0.title == "My run · ask" }!.id
        let check = host.starts.first { $0.title == "My run · check" }!.id
        host.complete(ask, questionsReply); await settle()

        let view = RunView(runner: runner, runID: id, git: FakeGit())
        view.select(node: "ask")
        let detail = try XCTUnwrap(view.detailView as? QuestionsDetailView)
        XCTAssertEqual(detail.key, "p/ask")
        XCTAssertEqual(detail.questionTexts, ["Which database?", "How many coupons per order?"])
        XCTAssertEqual(detail.placeholders, ["Postgres", "one"])
        XCTAssertFalse(detail.sendEnabled, "a sibling still runs")
        XCTAssertFalse(detail.bestGuessesEnabled)
        XCTAssertEqual(detail.stateText, "Waiting for the other branches to finish before you can answer.")
        detail.setAnswer(0, "SQLite")
        detail.tapSend()
        XCTAssertEqual(detail.answers, ["SQLite", ""], "a rejected answer keeps the fields")
        XCTAssertNil(runner.run(id)?.executions["p/ask"]?.questions?.first?.answer)

        host.complete(check, "ok"); await settle()
        XCTAssertTrue(view.detailView === detail)
        XCTAssertTrue(detail.sendEnabled)
        XCTAssertTrue(detail.bestGuessesEnabled)
        XCTAssertEqual(detail.answers, ["SQLite", ""])
        detail.tapBestGuesses()
        XCTAssertEqual(runner.run(id)?.executions["p/ask"]?.questions?.map(\.answer), [nil, nil],
                       "best guesses sends no answers")
        await settle()
        XCTAssertEqual(host.sends.last?.prompt, answersText("Postgres", "one"))
        XCTAssertTrue(view.detailView is StepDetailView, "the step works on the answers")
    }

    func testQuestionsDetailSendsTheFields() async throws {
        let (runner, host, _, id) = try await atQuestions()
        let view = RunView(runner: runner, runID: id, git: FakeGit())
        view.select(node: key)
        let detail = try XCTUnwrap(view.detailView as? QuestionsDetailView)
        XCTAssertTrue(detail.sendEnabled)
        detail.setAnswer(1, "three")
        detail.tapSend()
        XCTAssertEqual(runner.run(id)?.executions[key]?.questions?.map(\.answer), [nil, "three"])
        await settle()
        XCTAssertEqual(host.sends.last?.prompt, answersText("Postgres", "three"))
    }
}
