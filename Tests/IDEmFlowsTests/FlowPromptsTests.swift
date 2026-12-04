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

    // MARK: Final-review fixes

    func testPlanPromptAsksForTheSpecInTheMessage() {
        for allow in [true, false] {
            let p = FlowPrompts.plan(task: "x", allowQuestions: allow)
            XCTAssertTrue(p.contains("Reply with the spec in your message. Do not create or write files."), p)
        }
        XCTAssertTrue(FlowPrompts.answers([]).contains("Do not create or write files."))
        XCTAssertTrue(FlowPrompts.revise(feedback: "x").contains("Do not create or write files."))
    }

    func testSpecIsPickedFromTheTurnsMessages() {
        let spec = "## Goal\nG.\n## Approach\nA.\n## Changes\n- x"
        let longer = spec + "\n## Tests\n- t"
        XCTAssertEqual(FlowPrompts.plannerReply(["intro", spec, "I couldn't write the file; the spec is above."]), spec)
        XCTAssertEqual(FlowPrompts.plannerReply([spec, "noise", longer, "done"]), longer, "the longest spec-like message")
        XCTAssertEqual(FlowPrompts.plannerReply(["intro", spec]), spec)
        XCTAssertEqual(FlowPrompts.plannerReply(["old", "## Questions\n1. Q? — Guess: g"]), "## Questions\n1. Q? — Guess: g")
        XCTAssertEqual(FlowPrompts.plannerReply(["just prose", "more prose"]), "more prose", "nothing spec-like: the last message")
        XCTAssertEqual(FlowPrompts.plannerReply([]), "")
        // A last message that is a spec itself wins over a longer earlier one.
        XCTAssertEqual(FlowPrompts.plannerReply([longer, spec]), spec)
    }

    func testLooksLikeSpec() {
        XCTAssertTrue(FlowPrompts.looksLikeSpec("## Goal\nx"))
        XCTAssertTrue(FlowPrompts.looksLikeSpec("**Approach**\nx"))
        XCTAssertTrue(FlowPrompts.looksLikeSpec("# Changes:\n- a"))
        XCTAssertFalse(FlowPrompts.looksLikeSpec(""))
        XCTAssertFalse(FlowPrompts.looksLikeSpec("I couldn't write the file; the spec is above."))
        XCTAssertFalse(FlowPrompts.looksLikeSpec("The goal is to add dark mode."), "a heading, not a word in prose")
    }

    func testQuestionsStopAtTheNextHeadingAndAcceptDecoratedHeadings() {
        let reply = "## Questions\n1. Which DB? — **Guess:** SQLite\n\n## Notes\n1. Not a question\n"
        XCTAssertEqual(FlowPrompts.parsePlanner(reply), .questions([FlowQuestion(text: "Which DB?", guess: "SQLite")]))
        for heading in ["## **Questions**", "**Questions**", "## Questions:", "### questions", "**Questions:**"] {
            let r = "\(heading)\n1. Q1? — Guess: g1"
            XCTAssertEqual(FlowPrompts.parsePlanner(r), .questions([FlowQuestion(text: "Q1?", guess: "g1")]), heading)
        }
        // "Open questions" inside a spec keeps it a spec.
        let spec = "## Goal\nG.\n## Open questions\n1. Should X? — Guess: yes"
        XCTAssertEqual(FlowPrompts.parsePlanner(spec), .spec(spec))
    }
}
