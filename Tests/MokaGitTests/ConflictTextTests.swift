import XCTest
@testable import MokaGit

final class ConflictTextTests: XCTestCase {
    private let merge = "a\n<<<<<<< HEAD\nmine\n=======\ntheirs 1\ntheirs 2\n>>>>>>> feature/x\nz\n"

    func testReadsBothSidesAndTheirNames() throws {
        let c = try XCTUnwrap(ConflictText.conflicts(in: merge).first)
        XCTAssertEqual(ConflictText.conflicts(in: merge).count, 1)
        XCTAssertEqual([c.oursName, c.theirsName], ["HEAD", "feature/x"])
        XCTAssertEqual([c.ours, c.theirs], ["mine\n", "theirs 1\ntheirs 2\n"])
        XCTAssertNil(c.base)
        XCTAssertEqual(c.lines, 1..<7)
        XCTAssertEqual(c.oursLines, 2..<3)
        XCTAssertEqual(c.theirsLines, 4..<6)
        XCTAssertEqual((merge as NSString).substring(with: c.range), String(merge.dropFirst(2).dropLast(2)))
    }

    func testTakingASide() {
        let c = ConflictText.conflicts(in: merge)[0]
        func taking(_ s: ConflictText.Side) -> String { (merge as NSString).replacingCharacters(in: c.range, with: c.text(taking: s)) }
        XCTAssertEqual(taking(.ours), "a\nmine\nz\n")
        XCTAssertEqual(taking(.theirs), "a\ntheirs 1\ntheirs 2\nz\n")
        XCTAssertEqual(taking(.both), "a\nmine\ntheirs 1\ntheirs 2\nz\n")
    }

    func testDiff3BaseWithConflictsOfItsOwn() {
        let text = "<<<<<<< ours\n1\n||||||| merged common ancestors\n<<<<<<<<< Temporary merge branch 1\nb\n=========\nc\n>>>>>>>>> Temporary merge branch 2\n=======\n2\n>>>>>>> theirs\n"
        let all = ConflictText.conflicts(in: text)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all.first?.ours, "1\n")
        XCTAssertEqual(all.first?.theirs, "2\n")
        XCTAssertEqual(all.first?.base?.hasPrefix("<<<<<<<<< Temporary"), true)
    }

    func testWindowsEndingsLettersOutsideTheBMPAndNoFinalNewline() {
        let text = "😀\r\n<<<<<<< HEAD\r\né😀\r\n=======\r\n>>>>>>> x"
        let c = ConflictText.conflicts(in: text)
        XCTAssertEqual(c.first?.ours, "é😀\r\n")
        XCTAssertEqual(c.first?.theirs, "")
        XCTAssertEqual(c.first?.theirsName, "x")
        XCTAssertEqual(c.first.map { NSMaxRange($0.range) }, (text as NSString).length)
    }

    func testWhatOnlyLooksLikeAConflictIsNone() {
        XCTAssertEqual(ConflictText.conflicts(in: "Title\n=======\ntext\n"), [])
        XCTAssertEqual(ConflictText.conflicts(in: "<<<<<<< HEAD\nno end\n=======\n"), [])
        XCTAssertEqual(ConflictText.conflicts(in: "<<<<<<<HEAD\n=======\n>>>>>>> x\n"), [])
        // One that was half edited by hand does not swallow the next.
        XCTAssertEqual(ConflictText.conflicts(in: "<<<<<<< HEAD\nlost\n" + merge).map(\.ours), ["mine\n"])
    }

    func testTheWholeFileFromOneSide() {
        let two = merge + merge
        XCTAssertEqual(ConflictText.side(.ours, of: two), "a\nmine\nz\na\nmine\nz\n")
        XCTAssertEqual(ConflictText.side(.theirs, of: two), "a\ntheirs 1\ntheirs 2\nz\na\ntheirs 1\ntheirs 2\nz\n")
    }
}
