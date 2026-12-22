import XCTest
@testable import MokaCodeReview

final class DiffTests: XCTestCase {
    private let sample = """
    diff --git a/src/a.php b/src/a.php
    index 1111111..2222222 100644
    --- a/src/a.php
    +++ b/src/a.php
    @@ -1,3 +1,4 @@
     <?php
    -$old = 1;
    +$new = 1;
    +$extra = 2;
     return 1;
    diff --git a/src/b.php b/src/b.php
    new file mode 100644
    index 0000000..3333333
    --- /dev/null
    +++ b/src/b.php
    @@ -0,0 +1,2 @@
    +<?php
    +echo 1;
    """

    func testParsesFilesHunksAndLineNumbers() {
        let diff = ReviewDiffParser.parse(sample)
        XCTAssertEqual(diff.files.count, 2)

        let a = diff.files[0]
        XCTAssertEqual(a.oldPath, "src/a.php")
        XCTAssertEqual(a.newPath, "src/a.php")
        XCTAssertFalse(a.isNew)
        XCTAssertEqual(a.additions, 2)
        XCTAssertEqual(a.deletions, 1)
        XCTAssertEqual(a.hunks.count, 1)

        let lines = a.hunks[0].lines
        XCTAssertEqual(lines.map(\.kind), [.context, .deletion, .addition, .addition, .context])
        XCTAssertEqual(lines[0].oldLine, 1)
        XCTAssertEqual(lines[0].newLine, 1)
        XCTAssertEqual(lines[1].oldLine, 2)
        XCTAssertNil(lines[1].newLine)
        XCTAssertEqual(lines[2].newLine, 2)
        XCTAssertEqual(lines[2].content, "$new = 1;")
        XCTAssertEqual(lines[3].newLine, 3)
        XCTAssertEqual(lines[4].oldLine, 3)
        XCTAssertEqual(lines[4].newLine, 4)

        let b = diff.files[1]
        XCTAssertTrue(b.isNew)
        XCTAssertEqual(b.path, "src/b.php")
        XCTAssertEqual(b.headLines.map(\.newLine), [1, 2])
        XCTAssertEqual(diff.additions, 4)
        XCTAssertEqual(diff.deletions, 1)
    }

    func testTrailingNewlineOfGitOutputIsNotALine() {
        let diff = ReviewDiffParser.parse(sample + "\n")
        XCTAssertEqual(diff.files[1].headLines.map(\.newLine), [1, 2], "no phantom line 3 to anchor a finding on")
    }

    func testHeadLinesExcludeDeletions() {
        let a = ReviewDiffParser.parse(sample).files[0]
        XCTAssertEqual(a.headLines.map(\.newLine), [1, 2, 3, 4])
        XCTAssertNotNil(a.headLine(number: 3))
        XCTAssertNil(a.headLine(number: 99))
    }

    func testFindsFileByOldOrNewPath() {
        let diff = ReviewDiffParser.parse(sample)
        XCTAssertEqual(diff.file(path: "src/a.php")?.newPath, "src/a.php")
        XCTAssertEqual(diff.file(path: " src/b.php ")?.newPath, "src/b.php")
        XCTAssertNil(diff.file(path: "missing.php"))
    }

    func testSectionKeepsRawTextPerFile() {
        let diff = ReviewDiffParser.parse(sample)
        XCTAssertTrue(diff.files[0].section.hasPrefix("diff --git a/src/a.php b/src/a.php"))
        XCTAssertTrue(diff.files[0].section.contains("+$extra = 2;"))
        XCTAssertFalse(diff.files[0].section.contains("src/b.php"))
        XCTAssertTrue(diff.files[1].section.contains("+++ b/src/b.php"))
    }

    func testBinaryAndRenameHeaders() {
        let raw = """
        diff --git a/logo.png b/logo.png
        index 1111111..2222222 100644
        Binary files a/logo.png and b/logo.png differ
        diff --git a/old.php b/new.php
        similarity index 100%
        rename from old.php
        rename to new.php
        """
        let diff = ReviewDiffParser.parse(raw)
        XCTAssertEqual(diff.files.count, 2)
        XCTAssertTrue(diff.files[0].isBinary)
        XCTAssertTrue(diff.files[0].hunks.isEmpty)
        XCTAssertTrue(diff.files[1].isRenamed)
        XCTAssertEqual(diff.files[1].oldPath, "old.php")
        XCTAssertEqual(diff.files[1].newPath, "new.php")
    }

    func testHeaderPathsWithSpaces() {
        let paths = ReviewDiffParser.headerPaths("diff --git a/my dir/old.php b/my dir/new.php")
        XCTAssertEqual(paths.old, "my dir/old.php")
        XCTAssertEqual(paths.new, "my dir/new.php")
    }

    /// Git keeps the "\r" of a Windows line in the patch. Swift reads "\r\n" as one character, so splitting on "\n"
    /// characters glues those lines together and can swallow the next file's header.
    func testWindowsLineEndingsDoNotGlueLinesOrSwallowTheNextFile() {
        let raw = "diff --git a/a.php b/a.php\nindex 1..2 100644\n--- a/a.php\n+++ b/a.php\n@@ -1,2 +1,2 @@\n <?php\r\n-$a = 1;\r\n+$a = 2;\r\n"
            + "diff --git a/b.php b/b.php\nindex 1..2 100644\n--- a/b.php\n+++ b/b.php\n@@ -1 +1 @@\n-x\n+y\n"
        let diff = ReviewDiffParser.parse(raw)
        XCTAssertEqual(diff.files.map(\.path), ["a.php", "b.php"])
        XCTAssertEqual(diff.files[0].hunks.first?.lines.map(\.kind), [.context, .deletion, .addition])
        XCTAssertEqual(diff.files[0].additions, 1)
        XCTAssertEqual(diff.files[0].deletions, 1)
        XCTAssertEqual(diff.files[0].headLine(number: 2)?.content, "$a = 2;", "the line ending is not part of the content")
    }

    /// Git quotes and escapes names with special characters: the parser gives back the real name.
    func testQuotedPathsAreUnescaped() {
        let raw = """
        diff --git "a/b/dise\\303\\261o.swift" "b/b/dise\\303\\261o.swift"
        index 1..2 100644
        --- "a/b/dise\\303\\261o.swift"
        +++ "b/b/dise\\303\\261o.swift"
        @@ -1 +1 @@
        -a
        +b
        diff --git "a/q\\"uote\\tab.txt" "b/q\\"uote\\tab.txt"
        new file mode 100644
        index 0..2
        Binary files /dev/null and "b/q\\"uote\\tab.txt" differ
        """
        let diff = ReviewDiffParser.parse(raw)
        XCTAssertEqual(diff.files.map(\.path), ["b/diseño.swift", "q\"uote\tab.txt"])
        XCTAssertNotNil(diff.file(path: "b/diseño.swift"))
        XCTAssertEqual(diff.files[0].oldPath, "b/diseño.swift")
    }

    /// Git writes a tab after a name with spaces in the `---`/`+++` lines; it is not part of the name.
    func testNameWithSpacesKeepsNoTrailingTab() {
        let raw = "diff --git a/my file.txt b/my file.txt\nindex 1..2 100644\n--- a/my file.txt\t\n+++ b/my file.txt\t\n@@ -1 +1 @@\n-a\n+b\n"
        XCTAssertEqual(ReviewDiffParser.parse(raw).files.map(\.path), ["my file.txt"])
    }

    /// Only the prefix git adds is removed: a real folder called `b` stays.
    func testRenameToAFolderCalledBKeepsIt() {
        let raw = "diff --git a/x.txt b/b/x.txt\nsimilarity index 100%\nrename from x.txt\nrename to b/x.txt\n"
        let file = ReviewDiffParser.parse(raw).files[0]
        XCTAssertEqual(file.oldPath, "x.txt")
        XCTAssertEqual(file.newPath, "b/x.txt")
    }

    func testEmptyInput() {
        XCTAssertTrue(ReviewDiffParser.parse("").files.isEmpty)
    }
}
