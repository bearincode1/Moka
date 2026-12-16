import XCTest
import AppKit
@testable import MokaAgents

/// Which pieces of an agent's Markdown become file links, and where they point.
@MainActor
final class FileLinkTests: XCTestCase {
    private func link(_ markdown: String, at text: String) -> (path: String, line: Int)? {
        let s = MarkdownRenderer.render(markdown, font: .systemFont(ofSize: 13), codeFont: .monospacedSystemFont(ofSize: 12, weight: .regular))
        let r = (s.string as NSString).range(of: text)
        guard r.location != NSNotFound, let url = s.attribute(.link, at: r.location, effectiveRange: nil) as? URL else { return nil }
        return MarkdownRenderer.fileTarget(from: url)
    }

    private func check(_ markdown: String, at text: String, _ path: String, _ line: Int, _ l: UInt = #line) {
        let t = link(markdown, at: text)
        XCTAssertEqual(t?.path, path, markdown, line: l)
        XCTAssertEqual(t?.line, line, markdown, line: l)
    }

    func testLineRangesOpenAtTheirFirstLine() {
        for range in ["373-385", "373–385", "373:12"] {
            check("See `app/server.ts:\(range)`.", at: "app/server", "app/server.ts", 373)
            check("See app/server.ts:\(range).", at: "app/server", "app/server.ts", 373)
        }
        check("`a/b.swift#L10-L20`", at: "a/b", "a/b.swift", 10)
        check("[here](a/b.swift#L10)", at: "here", "a/b.swift", 10)
    }

    func testMarkdownLinksToFiles() {
        check("[here](Service.php:302)", at: "here", "Service.php", 302)   // not a URL with the scheme "Service.php"
        check("[here](</Users/me/My%20App/a.swift:3>)", at: "here", "/Users/me/My App/a.swift", 3)
        check("[here](file:///tmp/a%20b.txt)", at: "here", "/tmp/a b.txt", 1)
        check("[here](docs/guide)", at: "here", "docs/guide", 1)
    }

    func testProductNamesAreNotFiles() {
        for name in ["Node.js", "Next.js"] {
            XCTAssertNil(link("It runs on \(name) today", at: name))
            XCTAssertNil(link("It runs on `\(name)` today", at: name))
        }
        check("See src/node.js", at: "src/", "src/node.js", 1)
    }
}
