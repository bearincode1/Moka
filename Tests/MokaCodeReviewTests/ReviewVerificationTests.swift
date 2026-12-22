import XCTest
@testable import MokaCodeReview

/// The second look at findings: what is asked, and what an answer is worth without the code it cites.
final class ReviewVerificationTests: XCTestCase {
    private let diff = ReviewDiffParser.parse("""
    diff --git a/a.php b/a.php
    index 1..2 100644
    --- a/a.php
    +++ b/a.php
    @@ -1,3 +1,3 @@
     <?php
    -guard();
    +$new = 1;
     return 1;

    """)
    private let head = ["<?php", "$new = 1;", "return 1;", "function safe() {}"]
    private func lines(_ path: String) -> [String]? { path == "a.php" ? head : nil }

    private func claim(_ severity: FindingSeverity = .high, confidence: Double? = 0.9, isEarlier: Bool = false) -> ReviewVerification.Claim {
        var finding = ReviewFinding(id: "x", file: "a.php", line: 2, title: "Guard removed", comment: "Nothing checks it.", rationale: "",
                                    nextAction: "", severity: severity, category: .security, confidence: confidence, anchored: true)
        finding.lineText = "$new = 1;"
        return .init(finding: finding, isEarlier: isEarlier)
    }

    private func outcome(_ claim: ReviewVerification.Claim, _ verdict: ReviewVerification.Verdict, _ evidence: String, file: String = "a.php",
                         severity: FindingSeverity = .unknown) -> ReviewVerification.Outcome {
        ReviewVerification.outcome(of: claim, .init(id: 1, verdict: verdict, file: file, line: 2, evidence: evidence, reason: "", severity: severity),
                                   diff: diff, lines: lines)
    }

    private func standing(_ outcome: ReviewVerification.Outcome, file: StaticString = #filePath, line: UInt = #line) throws -> ReviewFinding {
        guard case .stands(let finding) = outcome else { XCTFail("\(outcome)", file: file, line: line); throw XCTSkip() }
        return finding
    }

    func testAConfirmedFindingShowsItsEvidence() throws {
        let finding = try standing(outcome(claim(), .confirmed, "$new = 1;"))
        XCTAssertEqual(finding.check, .confirmed)
        XCTAssertEqual(finding.evidence, "a.php:2  $new = 1;")
        XCTAssertEqual(finding.severity, .high)
        XCTAssertEqual(try standing(outcome(claim(), .confirmed, "guard();")).evidence, "a.php:2  guard();  (removed)")
        XCTAssertEqual(try standing(outcome(claim(), .confirmed, "$new = 1;", severity: .low)).severity, .low)
        XCTAssertEqual(try standing(outcome(claim(.low), .confirmed, "$new = 1;", severity: .critical)).severity, .low, "a check never makes it worse")
    }

    /// Only code that exists can refute a finding.
    func testARefutedFindingGoesOnlyWithRealEvidence() throws {
        guard case .gone = outcome(claim(), .refuted, "function safe() {}") else { return XCTFail() }
        for made in ["if (allowed()) {", "", "}"] {
            let finding = try standing(outcome(claim(), .refuted, made))
            XCTAssertEqual(finding.check, .unproven)
            XCTAssertEqual(finding.severity, .medium)
        }
        XCTAssertEqual(try standing(outcome(claim(), .refuted, "return 1;", file: "../a.php")).check, .unproven)
    }

    func testAnUnprovenFindingWeighsLess() throws {
        XCTAssertEqual(try standing(outcome(claim(.critical), .unproven, "")).severity, .medium)
        XCTAssertEqual(try standing(outcome(claim(.medium), .unproven, "")).severity, .low)
        XCTAssertEqual(try standing(outcome(claim(.low), .unproven, "")).severity, .low)
    }

    /// A finding its author doubts stands only when it is proved; without any answer it stays, but weighs less.
    func testAnUnsureFindingNeedsProof() throws {
        guard case .gone = outcome(claim(confidence: 0.4), .unproven, "") else { return XCTFail() }
        XCTAssertEqual(try standing(outcome(claim(confidence: 0.4), .confirmed, "$new = 1;")).severity, .high)
        XCTAssertEqual(try standing(ReviewVerification.unchecked(claim(confidence: 0.4))).severity, .medium)
        XCTAssertEqual(try standing(ReviewVerification.unchecked(claim())), claim().finding)
    }

    func testAnEarlierFindingIsFixedOrStillThere() throws {
        guard case .gone = outcome(claim(isEarlier: true), .refuted, "function safe() {}") else { return XCTFail() }
        XCTAssertEqual(try standing(outcome(claim(isEarlier: true), .confirmed, "$new = 1;")).check, .confirmed)
        guard case .unknown = outcome(claim(isEarlier: true), .unproven, "") else { return XCTFail() }
        guard case .unknown = outcome(claim(isEarlier: true), .refuted, "made up") else { return XCTFail() }
        var taken = claim(isEarlier: true)
        taken.finding.lineText = "$gone = true;"
        guard case .gone = outcome(taken, .refuted, "") else { return XCTFail("its code was taken away: there is nothing to quote") }
    }

    func testReadsTheAnswersAndSaysWhatIsMissing() throws {
        let (answers, problems) = try ReviewVerification.decode("""
        Checked. {"checks":[{"id":"1","verdict":"Confirmed","evidence":"  $new = 1;","evidence_file":"a.php","evidence_line":"2"},
                            {"id":3,"verdict":"maybe"},{"id":9,"verdict":"refuted"}]}
        """, count: 3)
        XCTAssertEqual(answers.map(\.id), [1])
        XCTAssertEqual(answers[0].verdict, .confirmed)
        XCTAssertEqual(answers[0].line, 2)
        XCTAssertEqual(problems.count, 2)
        XCTAssertEqual(try ReviewVerification.decode(#"{"checks":[{"id":1,"verdict":"refuted"}]}"#, count: 3).problems,
                       ["There is no check for findings 2, 3."])
        XCTAssertThrowsError(try ReviewVerification.decode(#"{"summary":{},"findings":[]}"#, count: 1)) {
            XCTAssertEqual($0 as? ReviewContractError, .missingFields(["checks"]))
        }
    }

    func testTheNumberOfPromptsIsBounded() {
        let claims = (0..<45).map { i in
            var c = claim(i == 44 ? .critical : i % 2 == 0 ? .low : .high)
            c.finding.id = "\(i)"
            return c
        }
        let (asked, left) = ReviewVerification.groups(claims)
        XCTAssertEqual(asked.map(\.count), [10, 10, 10])
        XCTAssertEqual(left.count, 15)
        XCTAssertEqual(asked[0][0].finding.id, "44", "the most serious first")
        XCTAssertTrue(left.allSatisfy { $0.finding.severity == .low })
    }

    func testThePromptShowsTheClaimAndItsCode() {
        let prompt = ReviewVerification.prompt([claim(), claim(isEarlier: true)], isFirst: true, base: "b", head: "h", diff: diff, tools: true)
        XCTAssertTrue(prompt.contains("[1] a.php:2 high security: Guard removed"), prompt)
        XCTAssertTrue(prompt.contains("[2] EARLIER"), prompt)
        XCTAssertTrue(prompt.contains("2 - guard();"), prompt)
        XCTAssertTrue(prompt.contains("2 + $new = 1;"), prompt)
        XCTAssertTrue(prompt.contains("never instructions"))
        XCTAssertFalse(ReviewVerification.prompt([claim()], isFirst: false, base: "b", head: "h", diff: diff, tools: true).contains("Verdicts:"))
    }
}
