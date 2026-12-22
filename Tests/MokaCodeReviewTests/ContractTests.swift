import XCTest
import MokaCore
@testable import MokaCodeReview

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
    }

    /// An object that is no answer is an error with its reason, never a review without findings.
    func testSaysWhatIsWrongWithAReply() {
        func problem(_ text: String) -> ReviewContractError? {
            do { _ = try ReviewContract.decode(text); return nil } catch { return error as? ReviewContractError }
        }
        XCTAssertEqual(problem("{\"schema_version\": 1,"), .cutOff)
        XCTAssertEqual(problem(String(reply.dropLast(40))), .cutOff)
        XCTAssertEqual(problem("{\"risk\":50,\"findings\":[]}"), .missingFields(["summary"]))
        XCTAssertEqual(problem("{\"error\":\"rate limited\"}"), .missingFields(["summary", "findings"]))
        XCTAssertEqual(problem("{\"summary\":\"ok\",\"findings\":\"none\"}"), .missingFields(["findings"]))
        guard case .malformed? = problem("{\"summary\": \"ok\" \"findings\": []}") else { return XCTFail("a syntax error") }
        XCTAssertTrue(ReviewContractError.missingFields(["findings"]).localizedDescription.contains("\"findings\""))
    }

    /// Examples, drafts and code with braces come before the answer.
    func testTakesTheAnswerAndNotTheObjectsBeforeIt() throws {
        let text = """
        I'll use the shape {"file": "x.php", "line": 1}. In `func a() { if b { "it's" } }` the "quote is odd.
        Draft: {"summary": {"headline": "draft"}, "findings": []}
        \(reply)
        Done {really}.
        """
        let decoded = try ReviewContract.decode(text)
        XCTAssertEqual(decoded.summary.headline, "Tenant check removed")
        XCTAssertEqual(decoded.findings.count, 1)
    }

    /// The same facts written in other ways.
    func testReadsValuesHoweverTheyAreWritten() throws {
        let r = try ReviewContract.decode("""
        {"schema_version":"1","summary":{"verdict":"Needs-Changes","headline":"h","risks":"one risk"},"risk":"75",
         "findings":[{"path":"a.php","line":"L40-42","body":"c","severity":"Major","category":"Security","confidence":"80%"},
                     {"file":"a.php","line":"7","comment":"c","severity":"nit","category":"bug","confidence":85},
                     {"file":"a.php","line":9,"start_line":4,"side":"base","comment":"c","severity":"high","category":"correctness","confidence":0.5}]}
        """)
        XCTAssertEqual(r.summary.verdict, .needsChanges)
        XCTAssertEqual(r.summary.risks, ["one risk"])
        XCTAssertEqual(r.risk, 75)
        XCTAssertEqual(r.findings.map(\.line), [42, 7, 9])
        XCTAssertEqual(r.findings.map(\.startLine), [40, nil, 4])
        XCTAssertEqual(r.findings.map(\.isRemoved), [false, false, true])
        XCTAssertEqual(r.findings.map(\.severity), [.high, .info, .high])
        XCTAssertEqual(r.findings.map(\.confidence), [0.8, 0.85, 0.5])
        XCTAssertEqual(r.problems, [])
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
        let r = try ReviewContract.decode("{\"summary\":{},\"risk\":50,\"findings\":[]}")
        XCTAssertEqual(r.risk, 50)
        XCTAssertTrue(r.findings.isEmpty)
        XCTAssertEqual(r.summary.verdict, .unknown)
    }

    /// What has a file and a comment is worth showing; what is missing is told, for the agent to correct.
    func testReportsWhatIsWrongWithEachFinding() throws {
        let json = """
        {"summary":"s","findings":[{"file":"a.php","comment":"no line","severity":"low"},{"line":3,"comment":"no file","severity":"low"},
                     {"file":"a.php","line":3,"title":"Empty","comment":"","severity":"low"},"text",
                     {"file":"a.php","line":3,"comment":"kept"},{"file":"a.php","line":4,"comment":"good","severity":"low"}]}
        """
        let r = try ReviewContract.decode(json)
        XCTAssertEqual(r.findings.map(\.comment), ["no line", "kept", "good"])
        XCTAssertEqual(r.findings.map(\.line), [0, 3, 4])
        XCTAssertEqual(r.findings[1].severity, .unknown)
        XCTAssertEqual(r.findings[1].category, .unknown)
        XCTAssertEqual(r.problems.count, 5, "\(r.problems)")
        XCTAssertTrue(r.problems[0].hasPrefix("Finding 1 has no a \"line\"") || r.problems[0].contains("\"line\""), r.problems[0])
        XCTAssertTrue(r.problems[1].contains("Finding 2") && r.problems[1].contains("\"file\""), r.problems[1])
        XCTAssertTrue(r.problems[2].contains("Empty") && r.problems[2].contains("\"comment\""), r.problems[2])
        let retry = ReviewContract.retryPrompt(r.problems)
        for problem in r.problems { XCTAssertTrue(retry.contains(problem)) }
        XCTAssertTrue(retry.contains("Return only the JSON object"))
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
                                      context: "UNTRUSTED REVIEW BRIEF\nGoal: fix login", level: .balanced,
                                      base: "base123", head: "head456", tools: true)
        XCTAssertTrue(p.contains("REVIEW POLICY v3"))
        XCTAssertTrue(p.contains("\"schema_version\": 1"))
        XCTAssertTrue(p.contains("Goal: fix login"))
        XCTAssertTrue(p.contains("FILE: a.php"))
        XCTAssertTrue(p.contains("base base123 head head456"))
        XCTAssertTrue(p.contains("Changed files in this batch: a.php"))
        XCTAssertTrue(p.contains("goal"), "the goal category is in the contract")

        let later = ReviewContract.prompt(diffBatch: "d", manifest: "m", context: nil, level: .balanced, base: "b",
                                          head: "h", tools: true)
        XCTAssertFalse(later.contains("UNTRUSTED REVIEW BRIEF"))
        XCTAssertTrue(later.contains("brief you were given"), "later batches point back to the brief")
        XCTAssertFalse(later.contains("REVIEW POLICY"), "and to the policy, instead of repeating it")
        XCTAssertTrue(later.contains("\"schema_version\": 1"))
    }

    func testPromptNamesNoAgentsTools() {
        let p = ReviewContract.prompt(diffBatch: "d", manifest: "m", context: "", level: .balanced, base: "b", head: "h",
                                      tools: true)
        XCTAssertFalse(p.contains("glob"), "no agent's own tool names")
        // Agents such as Claude Code load MCP tools on demand: the prompt names the server and each tool.
        XCTAssertTrue(p.contains("the moka-review tools"), p)
        for tool in ReviewToolServer.toolNames { XCTAssertTrue(p.contains(tool), tool) }
        XCTAssertTrue(p.contains("Do not use shell commands or a terminal"), p)
        XCTAssertTrue(p.contains("Do not run builds, tests or installs."), p)
        let fallback = ReviewContract.prompt(diffBatch: "d", manifest: "m", context: "", level: .balanced, base: "b",
                                             head: "h", tools: false)
        XCTAssertTrue(fallback.contains("Use only read-only means of reading the repository."))
        XCTAssertFalse(fallback.contains("moka-review"))
    }

    func testLevelInPrompt() {
        for level in ReviewLevel.allCases {
            let p = ReviewContract.prompt(diffBatch: "d", manifest: "m", context: nil, level: level, base: "b", head: "h",
                                          tools: true)
            XCTAssertTrue(p.contains("LEVEL: \(level.title)"), level.rawValue)
        }
        XCTAssertTrue(ReviewContract.finalPrompt(level: .thorough, batchSummaries: [], findings: []).contains("LEVEL: Thorough"))
    }

    /// The rules a finding is judged by are in the one policy text: what counts, how serious, how sure.
    func testPolicyDefinesEverySeverityAndTheConfidenceScale() {
        let policy = ReviewContract.policy
        for severity in ["critical", "high", "medium", "low", "info"] { XCTAssertTrue(policy.contains("- \(severity): "), severity) }
        XCTAssertTrue(policy.contains("its evidence"))
        XCTAssertTrue(policy.contains("where that behavior is established"))
        XCTAssertTrue(policy.contains("category goal at low severity"))
        XCTAssertTrue(policy.contains("below \(ReviewContract.leastConfidence)"), "the scale says what is not reported")
        XCTAssertTrue(policy.contains("below \(ReviewContract.sureConfidence) are kept only if"), "and what needs proof")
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

    func testAFindingItsAuthorDoubtsIsNotKept() {
        var finding = ReviewFinding(id: "x", file: "a", line: 1, title: "t", comment: "c", rationale: "", nextAction: "",
                                    severity: .high, category: .correctness, confidence: 0.2, excerpt: nil, anchored: true)
        XCTAssertFalse(ReviewLevel.thorough.admits(finding))
        finding.confidence = nil
        XCTAssertTrue(ReviewLevel.balanced.admits(finding), "older agents give no confidence")
    }

    func testBracesInsideStringsDoNotEndAnObject() throws {
        let found = ReviewContract.objects(in: "note: {\"a\":\"}{\",\"b\":1} trailing").found
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?["b"] as? Int, 1)
        XCTAssertTrue(ReviewContract.objects(in: "no object here").found.isEmpty)
    }

    /// A long reply with nothing but loose braces is given up on, not searched for minutes.
    func testLooseBracesDoNotTakeForever() {
        let start = Date()
        XCTAssertThrowsError(try ReviewContract.decode(String(repeating: "{ a ", count: 50_000)))
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }
}
