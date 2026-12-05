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
}
