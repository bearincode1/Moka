import Foundation
import XCTest
import IDEmCore
import IDEmTasks
@testable import IDEmAgents

final class PRDescriptionTests: XCTestCase {
    private var dir = ""

    override func setUp() {
        dir = NSTemporaryDirectory() + "prdesc-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    private func write(_ rel: String, _ text: String) throws {
        let path = dir + "/" + rel
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func context() -> PRContext {
        var c = PRContext(agentName: "Claude")
        c.request = "Let users apply coupon codes at checkout"
        c.task = TaskOrigin(source: .jira, key: "SHOP-12", url: URL(string: "https://jira.example.com/browse/SHOP-12"), title: "Coupons")
        c.artifacts = [PRArtifact(name: "proposal", text: "## Why\nCustomers asked."), PRArtifact(name: "design", text: "Use a table.")]
        c.checks = ["review (pass 2): approved", "run-tests: passed"]
        c.diffStat = " Sources/Coupon.swift | 40 ++++\n 1 file changed, 40 insertions(+)"
        c.files = ["Sources/Coupon.swift"]
        return c
    }

    func testTemplateLookupOrder() throws {
        XCTAssertNil(PRTemplate.find(in: dir))
        try write("docs/pull_request_template.md", "docs")
        XCTAssertEqual(PRTemplate.find(in: dir), "docs")
        try write(".github/pull_request_template.md", "github")
        XCTAssertEqual(PRTemplate.find(in: dir), "github")
        XCTAssertEqual(PRTemplate.paths.first, ".github/pull_request_template.md")
        XCTAssertEqual(PRTemplate.paths.last, ".gitlab/merge_request_templates/Default.md")
    }

    func testPromptCarriesContextAndCaps() {
        var c = context()
        let p = PRDescription.prompt(c, template: nil)
        for needle in ["Let users apply coupon codes", "SHOP-12", "https://jira.example.com/browse/SHOP-12", "proposal", "Customers asked.",
                       "design", "review (pass 2): approved", "1 file changed", "Sources/Coupon.swift",
                       "## Summary", "## Why", "## What changed", "## How it was checked", "## Notes for reviewers",
                       "## Left out / follow-ups", "TITLE:", "---"] {
            XCTAssertTrue(p.contains(needle), "missing \(needle)")
        }
        let withTemplate = PRDescription.prompt(c, template: "## Checklist\n- [ ] Tests")
        XCTAssertTrue(withTemplate.contains("Fill in this template"))
        XCTAssertTrue(withTemplate.contains("- [ ] Tests"))
        XCTAssertFalse(withTemplate.contains("## Notes for reviewers"))
        c.artifacts = [PRArtifact(name: "tasks", text: String(repeating: "x", count: 20_000))]
        let cut = PRDescription.prompt(c, template: nil)
        XCTAssertTrue(cut.contains(String(repeating: "x", count: 8_000) + "… (cut)"))
        XCTAssertFalse(cut.contains(String(repeating: "x", count: 8_001)))
    }

    func testParseReply() {
        XCTAssertEqual(PRDescription.parse("TITLE: Add x\n---\nbody")?.title, "Add x")
        XCTAssertEqual(PRDescription.parse("TITLE: Add x\n---\nbody")?.body, "body")
        let loose = PRDescription.parse("\nAdd coupons\n\n## Summary\nThings")
        XCTAssertEqual(loose?.title, "Add coupons")
        XCTAssertEqual(loose?.body, "## Summary\nThings")
        let fenced = PRDescription.parse("TITLE: T\n---\n```markdown\n## Summary\nS\n```\n")
        XCTAssertEqual(fenced?.body, "## Summary\nS")
        XCTAssertEqual(PRDescription.parse("# Add coupons\n---\nB")?.title, "Add coupons", "a heading marker is dropped")
        XCTAssertNil(PRDescription.parse("   \n "))
    }

    func testParseSkipsNarrationAndOuterFence() {
        let narrated = PRDescription.parse("I'll check the diff first.TITLE: Add X\n---\n## Summary\nS")
        XCTAssertEqual(narrated?.title, "Add X")
        XCTAssertEqual(narrated?.body, "## Summary\nS")
        let preamble = PRDescription.parse("Here is the description:\n\nTITLE: Add Y\n---\nBody")
        XCTAssertEqual(preamble?.title, "Add Y")
        XCTAssertEqual(preamble?.body, "Body")
        let fenced = PRDescription.parse("```markdown\nTITLE: Add Z\n---\nBody\n```")
        XCTAssertEqual(fenced?.title, "Add Z")
        XCTAssertEqual(fenced?.body, "Body")
        let bodyMention = PRDescription.parse("TITLE: First\n---\nTITLE: is a field in the form")
        XCTAssertEqual(bodyMention?.title, "First", "the first TITLE: wins")
        XCTAssertEqual(bodyMention?.body, "TITLE: is a field in the form")
        let code = PRDescription.parse("TITLE: T\n---\n## Summary\n```swift\nlet x = 1\n```")
        XCTAssertEqual(code?.body, "## Summary\n```swift\nlet x = 1\n```", "a closed code block in the body stays")
    }

    func testFallbackOutline() {
        let body = PRDescription.fallback(context(), template: nil, title: "Add coupons")
        for needle in ["## Summary", "Add coupons", "## Why", "Let users apply coupon codes", "SHOP-12", "## What changed",
                       "Sources/Coupon.swift", "## How it was checked", "run-tests: passed"] {
            XCTAssertTrue(body.contains(needle), "missing \(needle)")
        }
        XCTAssertTrue(body.hasSuffix(PRDescription.signature("Claude")))
        let bare = PRDescription.fallback(PRContext(agentName: "Codex"), template: nil, title: "T")
        XCTAssertTrue(bare.contains("## Summary") && bare.contains("## What changed"))
        XCTAssertFalse(bare.contains("## Why"))
        XCTAssertFalse(bare.contains("## How it was checked"))
        XCTAssertEqual(PRDescription.signature("Codex"), "Created with IDEm agent session (Codex)")
    }

    func testFallbackWithTemplate() {
        let template = "<!-- describe -->\n## Checklist\n- [ ] Tests"
        let body = PRDescription.fallback(context(), template: template, title: "T")
        XCTAssertTrue(body.hasPrefix(template))
        XCTAssertTrue(body.contains("## What changed"))
        XCTAssertTrue(body.hasSuffix(PRDescription.signature("Claude")))
    }
}
