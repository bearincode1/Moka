import XCTest
@testable import IDEmGitUI

final class ParserTests: XCTestCase {
    func testStatusZ() {
        let s = "M  a.php\0 M b.php\0?? c.php\0R  new.php\0old.php\0UU x\0"
        let e = GitParsers.parseStatusZ(s)
        XCTAssertEqual(e.count, 5)
        XCTAssertTrue(e[0].isStaged && !e[0].hasWorktreeChanges)
        XCTAssertTrue(!e[1].isStaged && e[1].hasWorktreeChanges)
        XCTAssertTrue(e[2].isUntracked)
        XCTAssertEqual(e[3].path, "new.php"); XCTAssertEqual(e[3].oldPath, "old.php")
        XCTAssertTrue(e[4].isConflicted)
    }

    func testNameStatusZ() {
        let f = GitParsers.parseNameStatusZ("A\0a.txt\0M\0b.txt\0R100\0old.txt\0new.txt\0D\0gone.txt\0")
        XCTAssertEqual(f.map(\.kind), [.added, .modified, .renamed, .deleted])
        XCTAssertEqual(f[2].oldPath, "old.txt"); XCTAssertEqual(f[2].path, "new.txt")
    }

    func testLogParsing() {
        let rec = ["abc123", "abc", "Ann", "a@x", "1700000000", "p1 p2", "HEAD -> main, tag: v1", "Subject", "Body\nmore"]
            .joined(separator: "\u{1f}") + "\u{1e}\n"
        let c = GitParsers.parseLog(rec + rec)
        XCTAssertEqual(c.count, 2)
        XCTAssertEqual(c[0].parents, ["p1", "p2"])
        XCTAssertEqual(c[0].refs, ["HEAD -> main", "tag: v1"])
        XCTAssertEqual(c[0].body, "Body\nmore")
        XCTAssertEqual(c[0].date.timeIntervalSince1970, 1700000000)
    }

    func testBlamePorcelain() {
        let sha1 = String(repeating: "a", count: 40), sha2 = String(repeating: "b", count: 40)
        let text = """
        \(sha1) 1 1 2
        author Ann
        author-mail <a@x>
        author-time 1700000000
        summary First
        filename f
        \tline one
        \(sha1) 2 2
        \tline two
        \(sha2) 1 3 1
        author Bob
        author-time 1700000100
        summary Second
        filename f
        \tline three

        """
        let b = GitParsers.parseBlamePorcelain(text)
        XCTAssertEqual(b.map(\.line), [0, 1, 2])
        XCTAssertEqual(b[1].author, "Ann")
        XCTAssertEqual(b[1].summary, "First")
        XCTAssertEqual(b[2].author, "Bob")
        XCTAssertEqual(b[2].sha, "bbbbbbb")
    }

    func testDiffAlignment() {
        let hunks = DiffAligner.hunks(old: ["a", "b", "c", "d"], new: ["a", "B", "c", "d", "e"])
        XCTAssertEqual(hunks, [DiffHunk(oldStart: 1, oldCount: 1, newStart: 1, newCount: 1),
                               DiffHunk(oldStart: 4, oldCount: 0, newStart: 4, newCount: 1)])
        let rows = DiffAligner.rows(old: ["a", "b", "c"], new: ["a", "x", "y", "c"])
        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(rows[1].left, .modified); XCTAssertEqual(rows[1].right, .modified)
        XCTAssertEqual(rows[2].left, .filler); XCTAssertEqual(rows[2].right, .added)
    }
}
