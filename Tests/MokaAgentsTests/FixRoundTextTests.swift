import Foundation
import XCTest
@testable import MokaAgents

final class FixRoundTextTests: XCTestCase {
    private let c1 = FixItem(id: "c1", kind: .comment, author: "ana", path: "a.php", line: 3, text: "Rename this.")
    private let c2 = FixItem(id: "c2", kind: .comment, author: "bo", text: "Why?")
    private let lint = FixItem(id: "check:lint@h", kind: .check, text: "lint", log: "<log>")
    private let conflict = FixItem(id: "conflict@h", kind: .conflict, text: "Conflicts with main")

    func testSummary() {
        XCTAssertEqual(FixRoundText.summary([c1, c1, c1, lint, conflict]), "3 comments, 1 failing check, a conflict")
        XCTAssertEqual(FixRoundText.summary([c1]), "1 comment")
        XCTAssertEqual(FixRoundText.summary([lint, lint]), "2 failing checks")
    }

    func testMessage() {
        let expected = """
        Review round 2: 1 comment, 1 failing check, a conflict

        Your pull request got review feedback. Fix what you agree with. Where you disagree or need a decision, do not change the code: write a reply instead, as a fenced block that starts with ```reply <comment id>. Do not commit, push, rebase or edit git history; Moka commits and pushes when the user approves.

        ## Comments
        - [c1] ana on a.php:3: Rename this.

        ## Failing checks
        ### lint
        <log>

        ## Conflict with main
        Moka merged origin/main into this branch. These files have conflict markers to resolve: a.php, b.php
        """
        XCTAssertEqual(FixRoundText.message(number: 2, items: [c1, lint, conflict], base: "main", conflictFiles: ["a.php", "b.php"]),
                       expected)
        let clean = FixRoundText.message(number: 1, items: [c2, conflict], base: "main", conflictFiles: [])
        XCTAssertTrue(clean.contains("- [c2] bo: Why?"))
        XCTAssertTrue(clean.hasSuffix("## Conflict with main\nMoka merged origin/main into this branch; it merged cleanly."))
        XCTAssertFalse(clean.contains("## Failing checks"))
    }

    func testRepliesParsed() {
        let reply = "Done.\n```reply c1\nI'd keep the name.\n```\n```reply zz\nNo.\n```\n```reply check:lint@h\nNo.\n```"
        XCTAssertEqual(FixRoundText.replies(in: reply, items: [c1, lint]), [FixReply(comment: c1, body: "I'd keep the name.")])
    }

    func testCommitMessage() {
        XCTAssertEqual(FixRoundText.commitMessage([c1, lint]), "Address review: 1 comment, 1 failing check")
    }
    func testFindingsMessage() {
        XCTAssertEqual(FixRoundText.findings(number: 1, findings: "a.php:1 [high] Wrong name"), """
        Review round 1: the run's reviewer found problems in this round's changes.

        a.php:1 [high] Wrong name

        Fix what you agree with. Do not commit, push, rebase or edit git history.
        """)
    }
}
