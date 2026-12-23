import XCTest
@testable import MokaWorkflows

final class StepTextTests: XCTestCase {
    func testVerdictLastLineWinsCaseInsensitive() {
        XCTAssertEqual(StepText.verdict(in: "VERDICT: APPROVED\n…\nverdict: changes_requested"), .changesRequested)
        XCTAssertEqual(StepText.verdict(in: "Verdict: Passed"), .passed)
        XCTAssertNil(StepText.verdict(in: "Looks good to me"))
    }

    /// The role files show the line in backticks, and models decorate it: none of that hides a verdict.
    func testVerdictIsReadThroughDecoration() {
        for line in ["**VERDICT: PASSED**", "`VERDICT: PASSED`", "**Verdict:** passed", "VERDICT: PASSED.", "- VERDICT: PASSED",
                     "> VERDICT: `PASSED`", "## VERDICT: PASSED", "VERDICT: **PASSED**", "VERDICT: PASSED — 12 tests",
                     "VERDICT: PASSED (12 tests)"] {
            XCTAssertEqual(StepText.verdict(in: "Report\n" + line), .passed, line)
        }
        for line in ["VERDICT: CHANGES REQUESTED", "**VERDICT: CHANGES_REQUESTED**", "VERDICT: changes-requested."] {
            XCTAssertEqual(StepText.verdict(in: line), .changesRequested, line)
        }
        // The instruction repeated, a hedge or a denial is not a verdict.
        for line in ["VERDICT: PASSED or FAILED", "VERDICT: PASSED / FAILED", "VERDICT: PASSED (or FAILED)", "VERDICT: NOT APPROVED",
                     "VERDICT: <PASSED|FAILED>", "VERDICT: PASSED, except for two tests", "The verdict: passed"] {
            XCTAssertNil(StepText.verdict(in: line), line)
        }
    }

    func testQuestionsReplyIsParsed() {
        let q = StepText.questions(in: "## Questions\n1. Which DB? — guess: Postgres\n2. Keep v1 API? (guess: yes)")
        XCTAssertEqual(q, [WorkflowQuestion(text: "Which DB?", guess: "Postgres"), WorkflowQuestion(text: "Keep v1 API?", guess: "yes")])
        XCTAssertNil(StepText.questions(in: "# Requirements\nAC-1 …"))
        XCTAssertNil(StepText.questions(in: "## Questions\nnone"))
    }

    func testQuestionsWithOptionsWhyAndARecommendation() {
        let reply = """
            I looked at the toggle first.

            ## Questions
            1. **Swap the light images on load?**
               Why: decides whether index.html lines 93-223 change.
               - Yes, include it (recommended) — fixes the flash for dark visitors
               - No, a separate change — smaller diff
            2. Default theme? — Guess: follow the OS
            """
        let q = try? XCTUnwrap(StepText.questions(in: reply))
        XCTAssertEqual(q?.count, 2)
        XCTAssertEqual(q?[0].text, "Swap the light images on load?")
        XCTAssertEqual(q?[0].why, "decides whether index.html lines 93-223 change.")
        XCTAssertEqual(q?[0].options, [
            QuestionOption(label: "Yes, include it", detail: "fixes the flash for dark visitors", recommended: true),
            QuestionOption(label: "No, a separate change", detail: "smaller diff"),
        ])
        XCTAssertEqual(q?[0].guess, "Yes, include it", "the recommended option is the guess")
        XCTAssertEqual(q?[1].options, [QuestionOption(label: "follow the OS", recommended: true)], "a guess is the one option")
        XCTAssertEqual(StepText.questionsNote(in: reply), "I looked at the toggle first.")
        XCTAssertNil(StepText.questionsNote(in: "## Questions\n1. A? — Guess: b"))
    }

    func testAnswersWithAskBackAndFollowUps() {
        var qs = [WorkflowQuestion(text: "A?", guess: "a"), WorkflowQuestion(text: "B?", guess: "b"),
                  WorkflowQuestion(text: "C?", guess: "c")]
        qs[1].answer = "bee"
        qs[2].answer = "What does C change?"; qs[2].askedBack = true
        let followUp = StepText.answers(qs, roundsLeft: 1)
        XCTAssertTrue(followUp.hasPrefix("Answers:\n1. A? — a\n2. B? — bee\n3. C? — The user asks back: What does C change?\n\n"), followUp)
        XCTAssertTrue(followUp.contains("answer the user's questions"), followUp)
        XCTAssertTrue(followUp.contains("at most 1 more round"), followUp)
        let last = StepText.answers(qs, roundsLeft: 0)
        XCTAssertTrue(last.hasSuffix("Now do the task."), last)
        XCTAssertTrue(last.contains("do not answer them in your reply"), last)
        XCTAssertEqual(StepText.answers([WorkflowQuestion(text: "A?", guess: "a")]), "Answers:\n1. A? — a\n\nNow do the task.")
    }

    func testQuestionsAreCappedAtFive() {
        let body = (1...7).map { "\($0). Q\($0)? — Guess: g" }.joined(separator: "\n")
        XCTAssertEqual(StepText.questions(in: "## Questions\n" + body)?.count, 5)
    }

    func testComposeForReadOnlyArtifact() {
        let role = WorkflowRole(id: "spec-writer", name: "", description: "", access: .readOnly, instructions: "ROLE", profile: nil, model: nil)
        let p = StepText.compose(role: role, prompt: "PROMPT", artifacts: [("requirements", ".moka/specs/s/requirements.md")], allowQuestions: false)
        XCTAssertTrue(p.hasPrefix("ROLE\n\nPROMPT\n\n" + StepText.contract), p)
        XCTAssertTrue(p.hasSuffix("\nYour final message is saved as requirements (.moka/specs/s/requirements.md): reply with the document only."), p)
        XCTAssertFalse(p.contains("reply with its full content"))
        XCTAssertFalse(p.contains("## Questions"))
    }

    func testComposeForWriteRoleAndQuestions() {
        let role = WorkflowRole(id: "coder", name: "", description: "", access: .write, instructions: "ROLE")
        let p = StepText.compose(role: role, prompt: "PROMPT", artifacts: [("a", "x/a.md"), ("b", "x/b.md")], allowQuestions: true)
        XCTAssertTrue(p.hasPrefix("ROLE\n\nPROMPT\nWrite a to x/a.md.\nWrite b to x/b.md.\n\n" + StepText.contract), p)
        XCTAssertTrue(p.contains(StepText.contract + "\nStart your final message with these lines, then add only what the step asks you to reply with:\nSTATUS: done\nCHANGED: <files you changed, or none>\nPROBLEMS: <what failed, is still broken or was left undone, or none>\n\nBefore writing it"), p)
        XCTAssertTrue(p.contains("at most 5 questions"))
        XCTAssertTrue(p.contains("scope, user-visible behavior, compatibility or acceptance criteria"), p)
        XCTAssertTrue(p.contains("as an assumption"), "minor doubts are decided and recorded, not asked")
        XCTAssertTrue(p.hasSuffix(StepText.questionFormat))
        XCTAssertTrue(p.hasSuffix("## Questions\n1. <question>\n   Why: <what the answer decides>\n"
            + "   - <option> (recommended) — <what choosing it means>\n   - <option> — <what choosing it means>"))
    }

    func testComposeWithRequiredQuestionsAsksBeforeWriting() {
        let role = WorkflowRole(id: "spec-writer", name: "", description: "", access: .readOnly, instructions: "ROLE")
        let p = StepText.compose(role: role, prompt: "PROMPT", artifacts: [("change", "x/change.md")], allowQuestions: true,
                                 requireQuestions: true)
        XCTAssertTrue(p.contains("Do not write it yet."), p)
        XCTAssertTrue(p.contains("between 1 and 5 questions"), p)
        XCTAssertFalse(p.contains("you may instead"), p)
        XCTAssertTrue(p.hasSuffix(StepText.questionFormat), p)
    }

    func testComposeForOtherReadOnlyStep() {
        let role = WorkflowRole(id: "reviewer", name: "", description: "", access: .readOnly, instructions: "ROLE")
        let p = StepText.compose(role: role, prompt: "PROMPT", artifacts: [], allowQuestions: false)
        XCTAssertEqual(p, "ROLE\n\nPROMPT\n\n" + StepText.contract
            + "\nStart your final message with `STATUS: done`, then give only what the step asks you to reply with.")
    }

    func testContractSaysWhatTheDesignAsksInFewWords() {
        XCTAssertTrue(StepText.contract.hasPrefix("You are one step of an automated recipe."))
        XCTAssertTrue(StepText.contract.contains("`STATUS: blocked — <reason>`"))
        XCTAssertLessThanOrEqual(StepText.contract.split(separator: " ").count, 120)
    }

    func testStatus() {
        XCTAssertEqual(StepText.status(in: "STATUS: done\nCHANGED: a.swift"), .done)
        XCTAssertEqual(StepText.status(in: "STATUS: blocked — no access to the database"), .blocked("no access to the database"))
        XCTAssertEqual(StepText.status(in: "status: BLOCKED"), .blocked(""))
        XCTAssertEqual(StepText.status(in: "\n\n  Status: Blocked: the spec is missing\nmore"), .blocked("the spec is missing"))
        XCTAssertEqual(StepText.status(in: "**STATUS: blocked - tests do not build**"), .blocked("tests do not build"))
        XCTAssertEqual(StepText.status(in: "Fixed it.\nSTATUS: blocked — x"), .done, "only the first line counts")
        // The contract shows the line in backticks; an agent that copies it, or decorates it, is still blocked.
        XCTAssertEqual(StepText.status(in: "`STATUS: blocked — the task names no file`"), .blocked("the task names no file"))
        XCTAssertEqual(StepText.status(in: "*STATUS: blocked — x*"), .blocked("x"))
        XCTAssertEqual(StepText.status(in: "> STATUS: blocked — x"), .blocked("x"))
        XCTAssertEqual(StepText.status(in: "# STATUS: blocked"), .blocked(""))
        XCTAssertEqual(StepText.status(in: "- **STATUS: blocked** — x"), .blocked("x"))
        XCTAssertEqual(StepText.status(in: "`STATUS: done`"), .done)
        XCTAssertEqual(StepText.status(in: "STATUS: blocked — `my_file.swift` is missing"), .blocked("`my_file.swift` is missing"))
        XCTAssertEqual(StepText.status(in: "All good"), .done, "no STATUS line means done")
        XCTAssertEqual(StepText.status(in: ""), .done)
        XCTAssertEqual(StepText.status(in: "STATUS: blockedness"), .done)
    }

    func testSlug() {
        XCTAssertEqual(StepText.slug("Coupon codes at Checkout!"), "coupon-codes-at-checkout")
        XCTAssertEqual(StepText.slug("!!"), "run")
        let long = StepText.slug(String(repeating: "ab ", count: 30))
        XCTAssertLessThanOrEqual(long.count, 40)
        XCTAssertFalse(long.hasSuffix("-"))
    }

    // MARK: Gate feedback

    func testGateFeedbackGroupsByArtifactAndAddsGeneral() {
        let c = [GateComment(id: UUID(), artifact: "requirements", quote: "The user can export the report to CSV", text: "Also Excel."),
                 GateComment(id: UUID(), artifact: "requirements", quote: "Exports run synchronously", text: "Use a queued job.")]
        XCTAssertEqual(StepText.gateFeedback(comments: c, general: "Keep it short."), """
        Comments on requirements.md:
        1. On "The user can export the report to CSV":
           Also Excel.
        2. On "Exports run synchronously":
           Use a queued job.

        General:
        Keep it short.
        """)
    }

    func testGateFeedbackFollowsTheGatesArtifactOrderAndKeepsExtensions() {
        let c = [GateComment(id: UUID(), artifact: "design", quote: "D", text: "d"),
                 GateComment(id: UUID(), artifact: "notes.txt", quote: "N", text: "n"),
                 GateComment(id: UUID(), artifact: "requirements", quote: "R", text: "r")]
        XCTAssertEqual(StepText.gateFeedback(comments: c, general: "", order: ["requirements", "design"]), """
        Comments on requirements.md:
        1. On "R":
           r

        Comments on design.md:
        1. On "D":
           d

        Comments on notes.txt:
        1. On "N":
           n
        """)
    }

    func testLongQuoteIsShortenedInTheMiddle() {
        let q = String(repeating: "a", count: 200) + String(repeating: "b", count: 200)
        let out = StepText.gateFeedback(comments: [GateComment(id: UUID(), artifact: "design", quote: q, text: "x")], general: "")
        XCTAssertTrue(out.contains(String(repeating: "a", count: 149) + "…" + String(repeating: "b", count: 150)))
        XCTAssertFalse(out.contains("General:"))
    }

    func testOnlyGeneralFeedbackIsTheTextAlone() {
        XCTAssertEqual(StepText.gateFeedback(comments: [], general: "  Shorter.  "), "Shorter.")
    }

    // MARK: - Final report

    func testFinalReportSkipsATrailingAcknowledgement() {
        let report = "STATUS: done\nCHANGED: none\n- `composer test` — FAIL\n\nVERDICT: FAILED"
        XCTAssertEqual(StepText.finalReport([report, "Acknowledged."]), report)
    }

    func testFinalReportIsTheLastReplyWhenNoneHasAResultLine() {
        XCTAssertEqual(StepText.finalReport(["Looking at the code.", "# Spec\nThe document."]), "# Spec\nThe document.")
        XCTAssertEqual(StepText.finalReport([]), "")
    }

    func testFinalReportTakesTheLatestOfSeveralResults() {
        XCTAssertEqual(StepText.finalReport(["VERDICT: FAILED", "STATUS: done\nVERDICT: PASSED", "ok"]),
                       "STATUS: done\nVERDICT: PASSED")
    }

    func testFinalReportKeepsAQuestionsReplyThatComesLast() {
        let questions = "## Questions\n1. Which table? — Guess: invoices"
        XCTAssertEqual(StepText.finalReport(["STATUS: done", questions]), questions)
    }
}
