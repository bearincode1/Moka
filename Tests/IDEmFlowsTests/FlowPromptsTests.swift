import XCTest
import IDEmCodeReview
@testable import IDEmFlows

final class FlowPromptsTests: XCTestCase {
    private func finding(_ title: String, _ sev: FindingSeverity, _ status: FindingStatus = .pending) -> ReviewFinding {
        ReviewFinding(id: title, file: "A/\(title).swift", line: 7, title: title, comment: "comment \(title)",
                      rationale: "r", nextAction: "do \(title)", severity: sev, category: .correctness,
                      anchored: true, status: status)
    }

    func testPlanPromptAsksForAShortSpecWithFixedSections() {
        let p = FlowPrompts.plan(task: "Add dark mode", allowQuestions: true)
        for s in ["Goal", "Approach", "Changes", "Tests", "Open questions", "one screen", "at most 5 questions", "Add dark mode"] {
            XCTAssertTrue(p.contains(s), s)
        }
        XCTAssertFalse(p.contains("PRD"))
        XCTAssertFalse(FlowPrompts.plan(task: "x", allowQuestions: false).contains("## Questions"))
    }

    func testParsesQuestionsWithGuesses() {
        let reply = "## Questions\n1. Which store? — Guess: SQLite\n2. Need migration?\n"
        XCTAssertEqual(FlowPrompts.parsePlanner(reply), .questions([
            FlowQuestion(text: "Which store?", guess: "SQLite"),
            FlowQuestion(text: "Need migration?", guess: ""),
        ]))
        let many = "## Questions\n" + (1...7).map { "\($0). Q\($0) - guess: G\($0)" }.joined(separator: "\n")
        guard case .questions(let qs) = FlowPrompts.parsePlanner(many) else { return XCTFail() }
        XCTAssertEqual(qs.count, 5)
        XCTAssertEqual(qs[4], FlowQuestion(text: "Q5", guess: "G5"))
    }

    func testUnstructuredReplyIsASpec() {
        XCTAssertEqual(FlowPrompts.parsePlanner("\n Here is my plan…\n"), .spec("Here is my plan…"))
        XCTAssertEqual(FlowPrompts.parsePlanner(""), .spec(""))
    }

    func testFixPromptListsBlockingFindingsOnly() {
        let fs = [finding("Hi", .high), finding("Med", .medium), finding("Low", .low), finding("Rej", .high, .rejected)]
        let p = FlowPrompts.fixFindings(fs, fullContext: nil)
        XCTAssertTrue(p.contains("A/Hi.swift:7") && p.contains("A/Med.swift:7") && p.contains("do Hi"))
        XCTAssertFalse(p.contains("Low")); XCTAssertFalse(p.contains("Rej"))
        XCTAssertFalse(p.contains("SPECTEXT"))
        let full = FlowPrompts.fixFindings(fs, fullContext: (task: "T", spec: "SPECTEXT", diffStat: "1 file"))
        XCTAssertTrue(full.contains("SPECTEXT") && full.contains("1 file"))
    }

    func testAnswersAndRevise() {
        let a = FlowPrompts.answers([FlowQuestion(text: "Q1", guess: "G1", answer: "Mine"), FlowQuestion(text: "Q2", guess: "G2")])
        XCTAssertTrue(a.contains("Mine") && a.contains("use your best guess: G2"))
        XCTAssertTrue(FlowPrompts.revise(feedback: "shorter").contains("shorter"))
        let c = FlowPrompts.code(task: "T", spec: "S")
        XCTAssertTrue(c.contains("T") && c.contains("S") && c.contains("tests"))
    }
}
