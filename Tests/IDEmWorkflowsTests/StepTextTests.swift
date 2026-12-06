import XCTest
@testable import IDEmWorkflows

final class StepTextTests: XCTestCase {
    func testVerdictLastLineWinsCaseInsensitive() {
        XCTAssertEqual(StepText.verdict(in: "VERDICT: APPROVED\n…\nverdict: changes_requested"), .changesRequested)
        XCTAssertEqual(StepText.verdict(in: "Verdict: Passed"), .passed)
        XCTAssertNil(StepText.verdict(in: "Looks good to me"))
    }

    func testQuestionsReplyIsParsed() {
        let q = StepText.questions(in: "## Questions\n1. Which DB? — guess: Postgres\n2. Keep v1 API? (guess: yes)")
        XCTAssertEqual(q, [WorkflowQuestion(text: "Which DB?", guess: "Postgres"), WorkflowQuestion(text: "Keep v1 API?", guess: "yes")])
        XCTAssertNil(StepText.questions(in: "# Requirements\nAC-1 …"))
        XCTAssertNil(StepText.questions(in: "## Questions\nnone"))
    }

    func testQuestionsAreCappedAtFive() {
        let body = (1...7).map { "\($0). Q\($0)? — Guess: g" }.joined(separator: "\n")
        XCTAssertEqual(StepText.questions(in: "## Questions\n" + body)?.count, 5)
    }

    func testComposeForReadOnlyArtifact() {
        let role = WorkflowRole(id: "spec-writer", name: "", description: "", access: .readOnly, instructions: "ROLE", profile: nil, model: nil)
        let p = StepText.compose(role: role, prompt: "PROMPT", artifacts: [("requirements", ".idem/specs/s/requirements.md")], allowQuestions: false)
        XCTAssertTrue(p.hasPrefix("ROLE\n\nPROMPT"))
        XCTAssertTrue(p.contains("Your final reply is saved as requirements (.idem/specs/s/requirements.md)"))
        XCTAssertFalse(p.contains("## Questions"))
    }

    func testComposeForWriteRoleAndQuestions() {
        let role = WorkflowRole(id: "coder", name: "", description: "", access: .write, instructions: "ROLE")
        let p = StepText.compose(role: role, prompt: "PROMPT", artifacts: [("a", "x/a.md"), ("b", "x/b.md")], allowQuestions: true)
        XCTAssertTrue(p.contains("Write a to x/a.md.\nWrite b to x/b.md."))
        XCTAssertTrue(p.contains("at most 5 questions"))
        XCTAssertTrue(p.contains("## Questions"))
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
}
