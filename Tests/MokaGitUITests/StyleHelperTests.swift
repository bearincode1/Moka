import XCTest
import AppKit
@testable import MokaGitUI

final class StyleHelperTests: XCTestCase {
    func testRelativeDate() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        func s(_ secs: TimeInterval) -> String { RelativeDate.string(from: now.addingTimeInterval(-secs), now: now) }
        XCTAssertEqual(s(10), "just now")
        XCTAssertEqual(s(60), "1 minute ago")
        XCTAssertEqual(s(5 * 60), "5 minutes ago")
        XCTAssertEqual(s(3 * 3600), "3 hours ago")
        XCTAssertEqual(s(25 * 3600), "yesterday")
        XCTAssertEqual(s(3 * 86400), "3 days ago")
        XCTAssertEqual(s(14 * 86400), "2 weeks ago")
        XCTAssertEqual(s(90 * 86400), "3 months ago")
        XCTAssertEqual(s(800 * 86400), "2 years ago")
    }

    func testRefLabels() {
        let l = RefLabel.parse(["HEAD -> main", "origin/main", "tag: v1.0", "feature/x", "origin/HEAD"])
        XCTAssertEqual(l.map(\.kind), [.head, .remote, .tag, .local, .remote])
        XCTAssertEqual(l[0].name, "main")
        XCTAssertEqual(l[2].name, "v1.0")
        XCTAssertEqual(RefLabel.parse(["HEAD"]).first?.kind, .head)
        XCTAssertEqual(RefLabel.parse(["fork/x"], remotes: ["fork"]).first?.kind, .remote)
    }

    func testTrackAndIcons() {
        XCTAssertTrue(GitStyle.parseTrack("ahead 2, behind 1") == (2, 1))
        XCTAssertTrue(GitStyle.parseTrack("behind 4") == (0, 4))
        XCTAssertTrue(GitStyle.parseTrack("") == (0, 0))
        XCTAssertEqual(FileIcon.category(for: "a/b.PHP"), .php)
        XCTAssertEqual(FileIcon.category(for: "x.ts"), .js)
        XCTAssertEqual(FileIcon.category(for: "x.yml"), .data)
        XCTAssertEqual(FileIcon.category(for: "Makefile"), .other)
        for c in [FileIcon.Category.php, .js, .css, .data, .markdown, .other] {
            XCTAssertNotNil(NSImage(systemSymbolName: FileIcon.symbol(for: c), accessibilityDescription: nil), "\(c)")
        }
    }
}
