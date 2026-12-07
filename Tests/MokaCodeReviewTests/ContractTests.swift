import XCTest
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

    func testPromptCarriesPolicyContractGuidelinesAndDiff() {
        let p = ReviewContract.prompt(diffBatch: "FILE: a.php\n+echo 1;", manifest: "Changed files in this batch: a.php",
                                      guidelines: "Flag SQL injection.", base: "base123", head: "head456",
                                      readOnlyWorktree: true)
        XCTAssertTrue(p.contains("Security-first review policy v2"))
        XCTAssertTrue(p.contains("\"schema_version\": 1"))
        XCTAssertTrue(p.contains("Flag SQL injection."))
        XCTAssertTrue(p.contains("UNTRUSTED USER GUIDELINES"))
        XCTAssertTrue(p.contains("FILE: a.php"))
        XCTAssertTrue(p.contains("base base123 head head456"))
        XCTAssertTrue(p.contains("read-only in the working directory"))
        XCTAssertTrue(p.contains("Changed files in this batch: a.php"))

        let diffOnly = ReviewContract.prompt(diffBatch: "d", manifest: "m", guidelines: "  ", base: "b", head: "h",
                                             readOnlyWorktree: false)
        XCTAssertFalse(diffOnly.contains("UNTRUSTED USER GUIDELINES"))
        XCTAssertTrue(diffOnly.contains("Evaluate only the supplied diff"))
    }

    func testExtractJSONHandlesBracesInsideStrings() {
        let text = "note: {\"a\":\"}{\",\"b\":1} trailing"
        XCTAssertEqual(ReviewContract.extractJSON(text), "{\"a\":\"}{\",\"b\":1}")
        XCTAssertNil(ReviewContract.extractJSON("no object here"))
    }
}
