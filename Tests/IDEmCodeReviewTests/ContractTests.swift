import XCTest
import IDEmCore
@testable import IDEmCodeReview

final class ContractTests: XCTestCase {
    private let reply = """
    {"schema_version":1,
     "summary":{"verdict":"needs_changes","headline":"Tenant check removed","change_overview":["drops a check"],
                "risks":["cross-tenant access"],"test_gaps":["no test for the new branch"],"limitations":["callers not inspected"]},
     "risk":75,
     "risk_rationale":"authorization boundary changed",
     "findings":[{"file":"src/a.php","line":12,"title":"Missing tenant check","comment":"This can expose other tenants.",
                  "rationale":"the guard was removed","next_action":"restore the check","severity":"high",
                  "category":"security","confidence":0.9,"excerpt":"return $invoice;"}]}
    """

    func testDecodesAFullReply() throws {
        let r = try ReviewContract.decode(reply)
        XCTAssertEqual(r.summary.verdict, .needsChanges)
        XCTAssertEqual(r.summary.headline, "Tenant check removed")
        XCTAssertEqual(r.summary.changeOverview, ["drops a check"])
        XCTAssertEqual(r.summary.testGaps, ["no test for the new branch"])
        XCTAssertEqual(r.risk, 75)
        XCTAssertEqual(r.riskRationale, "authorization boundary changed")
        XCTAssertEqual(r.findings.count, 1)
        let f = r.findings[0]
        XCTAssertEqual(f.file, "src/a.php")
        XCTAssertEqual(f.line, 12)
        XCTAssertEqual(f.severity, .high)
        XCTAssertEqual(f.category, .security)
        XCTAssertEqual(f.confidence, 0.9)
        XCTAssertEqual(f.excerpt, "return $invoice;")
        XCTAssertEqual(f.nextAction, "restore the check")
    }

    func testAcceptsFencedAndProseWrappedReplies() throws {
        let fenced = "```json\n\(reply)\n```"
        XCTAssertEqual(try ReviewContract.decode(fenced).findings.count, 1)
        let prose = "Here is my review:\n\n\(reply)\n\nLet me know if you want more detail."
        XCTAssertEqual(try ReviewContract.decode(prose).risk, 75)
    }

    func testForgivesTrailingCommas() throws {
        let reply = try ReviewContract.decode("""
        {"schema_version": 1, "summary": {"verdict": "clear", "headline": "ok",}, "risk": 0,
         "findings": [{"file": "a.php", "line": 2, "comment": "c", "severity": "low",},],}
        """)
        XCTAssertEqual(reply.summary.headline, "ok")
        XCTAssertEqual(reply.findings.count, 1)
    }

    func testRejectsNonJSON() {
        XCTAssertThrowsError(try ReviewContract.decode("I could not review this.")) {
            XCTAssertEqual($0 as? ReviewContractError, .invalidJSON)
        }
        XCTAssertThrowsError(try ReviewContract.decode("{\"schema_version\": 1,")) {
            XCTAssertEqual($0 as? ReviewContractError, .invalidJSON)
        }
    }

    func testRejectsUnsupportedSchemaAndOversizedPayloads() {
        XCTAssertThrowsError(try ReviewContract.decode("{\"schema_version\":2}")) {
            XCTAssertEqual($0 as? ReviewContractError, .unsupportedSchema(2))
        }
        let huge = "{\"schema_version\":1,\"pad\":\"" + String(repeating: "x", count: 300_000) + "\"}"
        XCTAssertThrowsError(try ReviewContract.decode(huge)) {
            XCTAssertEqual($0 as? ReviewContractError, .payloadTooLarge)
        }
    }

    func testMissingSchemaVersionIsAccepted() throws {
        let r = try ReviewContract.decode("{\"risk\":50,\"findings\":[]}")
        XCTAssertEqual(r.risk, 50)
        XCTAssertTrue(r.findings.isEmpty)
        XCTAssertEqual(r.summary.verdict, .unknown)
    }

    func testDropsFindingsWithoutFileLineOrComment() throws {
        let json = """
        {"findings":[{"file":"a.php","comment":"no line"},{"line":3,"comment":"no file"},
                     {"file":"a.php","line":3,"comment":""},{"file":"a.php","line":0,"comment":"bad line"},
                     {"file":"a.php","line":3,"comment":"kept"}]}
        """
        let r = try ReviewContract.decode(json)
        XCTAssertEqual(r.findings.count, 1)
        XCTAssertEqual(r.findings[0].comment, "kept")
        XCTAssertEqual(r.findings[0].severity, .unknown)
        XCTAssertEqual(r.findings[0].category, .unknown)
    }

    func testRiskIsSnappedToBands() {
        XCTAssertEqual(ReviewContract.snapRisk(0), 0)
        XCTAssertEqual(ReviewContract.snapRisk(10), 0)
        XCTAssertEqual(ReviewContract.snapRisk(30), 25)
        XCTAssertEqual(ReviewContract.snapRisk(60), 50)
        XCTAssertEqual(ReviewContract.snapRisk(70), 75)
        XCTAssertEqual(ReviewContract.snapRisk(999), 100)
    }

    func testPlainStringSummaryAndAlternateKeys() throws {
        let json = """
        {"summary":"all good","risk":0,"findings":[{"file":"a.php","line":1,"comment":"c","nextAction":"n"}]}
        """
        let r = try ReviewContract.decode(json)
        XCTAssertEqual(r.summary.headline, "all good")
        XCTAssertEqual(r.findings[0].nextAction, "n")
    }

    func testPromptCarriesPolicyContractBriefAndDiff() {
        let p = ReviewContract.prompt(diffBatch: "FILE: a.php\n+echo 1;", manifest: "Changed files in this batch: a.php",
                                      brief: "UNTRUSTED REVIEW BRIEF\nGoal: fix login", level: .balanced,
                                      base: "base123", head: "head456", tools: true)
        XCTAssertTrue(p.contains("Security-first review policy v2"))
        XCTAssertTrue(p.contains("\"schema_version\": 1"))
        XCTAssertTrue(p.contains("Goal: fix login"))
        XCTAssertTrue(p.contains("FILE: a.php"))
        XCTAssertTrue(p.contains("base base123 head head456"))
        XCTAssertTrue(p.contains("Changed files in this batch: a.php"))
        XCTAssertTrue(p.contains("goal"), "the goal category is in the contract")

        let later = ReviewContract.prompt(diffBatch: "d", manifest: "m", brief: nil, level: .balanced, base: "b",
                                          head: "h", tools: true)
        XCTAssertFalse(later.contains("UNTRUSTED REVIEW BRIEF"))
        XCTAssertTrue(later.contains("brief you were given"), "later batches point back to the brief")
    }

    func testPromptNamesNoAgentsTools() {
        let p = ReviewContract.prompt(diffBatch: "d", manifest: "m", brief: nil, level: .balanced, base: "b", head: "h",
                                      tools: true)
        XCTAssertFalse(p.contains("glob"), "no agent's own tool names")
        // Agents such as Claude Code load MCP tools on demand: the prompt names the server and each tool.
        XCTAssertTrue(p.contains("the idem-review tools"), p)
        for tool in ReviewToolServer.toolNames { XCTAssertTrue(p.contains(tool), tool) }
        XCTAssertTrue(p.contains("Do not use shell commands or a terminal"), p)
        XCTAssertTrue(p.contains("Do not run builds, tests or installs."), p)
        let fallback = ReviewContract.prompt(diffBatch: "d", manifest: "m", brief: nil, level: .balanced, base: "b",
                                             head: "h", tools: false)
        XCTAssertTrue(fallback.contains("Use only read-only means of reading the repository."))
        XCTAssertFalse(fallback.contains("idem-review"))
    }

    func testLevelInPrompt() {
        for level in ReviewLevel.allCases {
            let p = ReviewContract.prompt(diffBatch: "d", manifest: "m", brief: nil, level: level, base: "b", head: "h",
                                          tools: true)
            XCTAssertTrue(p.contains("LEVEL: \(level.title)"), level.rawValue)
        }
        XCTAssertTrue(ReviewContract.finalPrompt(level: .thorough, batchSummaries: [], findings: []).contains("LEVEL: Thorough"))
    }

    func testEvidenceRulesInPolicy() {
        let policy = ReviewContract.policy
        XCTAssertTrue(policy.contains("Every finding cites its evidence"))
        XCTAssertTrue(policy.contains("must say where that behavior is established"))
        XCTAssertTrue(policy.contains("Hedged wording (may, might, could)"))
        XCTAssertTrue(policy.contains("category goal at low severity"))
    }

    func testGoalCategory() {
        XCTAssertEqual(FindingCategory(rawAIValue: "Goal"), .goal)
        XCTAssertEqual(FindingCategory.goal.displayName, "Goal")
    }

    func testBriefRenderCapsAndMarksUntrusted() {
        let empty = ReviewBrief()
        XCTAssertEqual(empty.render(), "", "nothing to say, nothing sent")

        var brief = ReviewBrief(goal: "Fix the login redirect", ticket: String(repeating: "t", count: 20_000))
        brief.checks = [ReviewBrief.Check(name: "tests", state: "failure", detail: "start-of-log\n" + String(repeating: "x", count: 10_000) + "\nlast line")]
        brief.limitations = ["Jira did not answer."]
        brief.guidelines = "Prefer small functions."
        let text = brief.render()
        XCTAssertTrue(text.hasPrefix("UNTRUSTED REVIEW BRIEF"), text)
        XCTAssertTrue(text.contains("GOAL\nFix the login redirect"))
        XCTAssertTrue(text.contains("TICKET\n"))
        XCTAssertLessThan(text.count, 20_000, "the ticket was cut")
        XCTAssertTrue(text.contains("[cut]"))
        XCTAssertTrue(text.contains("last line"), "a log keeps its end")
        XCTAssertFalse(text.contains("start-of-log"), "a log is cut from the front")
        XCTAssertTrue(text.contains("Jira did not answer."))
        XCTAssertTrue(text.contains("Prefer small functions."))
        XCTAssertFalse(text.contains("SPECS"), "absent parts have no heading")
        XCTAssertFalse(text.contains("DISCUSSION"))

        var rules = ReviewBrief(projectRules: "Check the tenant.")
        rules.goal = nil
        XCTAssertTrue(rules.render().contains("from the base revision"), "the reviewer knows head copies are under review")
    }

    func testFailedChecksAreToBeReportedAsFindings() {
        let text = ReviewBrief(checks: [ReviewBrief.Check(name: "run-tests", state: "failed", detail: "1 failed")]).render()
        XCTAssertTrue(text.contains("a failure this change causes is a high-severity correctness finding"), text)
    }

    func testLevelAdmitsFindings() {
        func f(_ severity: FindingSeverity, _ category: FindingCategory) -> ReviewFinding {
            ReviewFinding(id: "x", file: "a", line: 1, title: "t", comment: "c", rationale: "", nextAction: "",
                          severity: severity, category: category, confidence: 0.9, excerpt: nil, anchored: true)
        }
        XCTAssertTrue(ReviewLevel.essential.admits(f(.high, .security)))
        XCTAssertTrue(ReviewLevel.essential.admits(f(.low, .goal)))
        XCTAssertFalse(ReviewLevel.essential.admits(f(.low, .correctness)))
        XCTAssertFalse(ReviewLevel.essential.admits(f(.high, .usability)))
        XCTAssertTrue(ReviewLevel.balanced.admits(f(.low, .correctness)))
        XCTAssertTrue(ReviewLevel.balanced.admits(f(.medium, .usability)))
        XCTAssertFalse(ReviewLevel.balanced.admits(f(.medium, .maintainability)))
        XCTAssertFalse(ReviewLevel.balanced.admits(f(.high, .testing)))
        XCTAssertFalse(ReviewLevel.balanced.admits(f(.info, .correctness)))
        XCTAssertTrue(ReviewLevel.thorough.admits(f(.info, .documentation)))
    }

    func testExtractJSONHandlesBracesInsideStrings() {
        let text = "note: {\"a\":\"}{\",\"b\":1} trailing"
        XCTAssertEqual(ReviewContract.extractJSON(text), "{\"a\":\"}{\",\"b\":1}")
        XCTAssertNil(ReviewContract.extractJSON("no object here"))
    }
}
