import XCTest
@testable import MokaApp
@testable import MokaCore

final class AppLogicTests: XCTestCase {
    func testFuzzyPrefersWordStarts() {
        let a = Fuzzy.score("uc", "UserController.php")!
        let b = Fuzzy.score("uc", "bucket.php")!
        XCTAssertGreaterThan(a, b)
        XCTAssertNil(Fuzzy.score("xyz", "UserController.php"))
    }

    @MainActor func testRankFilesBasenameFirstAndVendorLast() {
        let files = ["vendor/laravel/framework/src/UserController.php", "app/Http/Controllers/UserController.php",
                     "app/Models/User.php", "tests/Feature/UserControllerTest.php"]
        let ranked = ProjectWindowController.rankFiles("UserCon", files: files, recent: [], root: "/r")
        XCTAssertEqual(ranked.first, "app/Http/Controllers/UserController.php")
        XCTAssertEqual(ranked.last, "vendor/laravel/framework/src/UserController.php")
        XCTAssertFalse(ranked.contains("app/Models/User.php"))
    }

    @MainActor func testRankFilesWithPath() {
        let files = ["app/Http/Controllers/UserController.php", "app/Models/User.php"]
        let ranked = ProjectWindowController.rankFiles("models/user", files: files, recent: [], root: "/r")
        XCTAssertEqual(ranked.first, "app/Models/User.php")
    }

    func testPHPLintParsing() {
        let out = "PHP Parse error:  syntax error, unexpected token \"}\" in Standard input code on line 3\nErrors parsing Standard input code"
        let d = PHPLint.parse(out, text: "<?php\n$a = 1\n}\n")
        XCTAssertEqual(d.count, 1)
        XCTAssertEqual(d[0].range.start.line, 2)
        XCTAssertEqual(d[0].severity, .error)
        XCTAssertTrue(d[0].message.hasPrefix("syntax error"))
    }

    func testPHPLintCleanOutput() {
        XCTAssertTrue(PHPLint.parse("No syntax errors detected in Standard input code", text: "<?php").isEmpty)
    }

    func testPSR4Template() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: root + "/src/Service", withIntermediateDirectories: true)
        try #"{"autoload":{"psr-4":{"App\\":"src/"}}}"#.write(toFile: root + "/composer.json", atomically: true, encoding: .utf8)
        let content = FileTemplates.content(for: root + "/src/Service/Mailer.php", root: root)
        XCTAssertTrue(content.contains("namespace App\\Service;"), content)
        XCTAssertTrue(content.contains("class Mailer"))
        let iface = FileTemplates.content(for: root + "/src/PaymentInterface.php", root: root)
        XCTAssertTrue(iface.contains("namespace App;"))
        XCTAssertTrue(iface.contains("interface PaymentInterface"))
    }

    @MainActor func testWordAtOffset() {
        let t = "$user->save();"
        XCTAssertEqual(ProjectWindowController.word(in: t, at: 2), "$user")
        XCTAssertEqual(ProjectWindowController.word(in: t, at: 8), "save")
    }
}

final class HTTPFileTests: XCTestCase {
    let file = """
    @host = http://localhost:8000

    ### List users
    GET {{host}}/api/users
        ?page=2
    Accept: application/json

    ### Create
    POST {{host}}/api/users HTTP/1.1
    Content-Type: application/json
    Authorization: Bearer {{token}}

    {"name": "Ada"}

    ###
    DELETE https://example.com/x
    """

    func testParsesBlockUnderCursor() {
        let off = (file as NSString).range(of: "Content-Type").location
        let r = HTTPFile.request(in: file, at: off, variables: ["token": "abc"])!
        XCTAssertEqual(r.method, "POST")
        XCTAssertEqual(r.url, "http://localhost:8000/api/users")
        XCTAssertEqual(r.headers.first { $0.0 == "Authorization" }?.1, "Bearer abc")
        XCTAssertEqual(r.body, "{\"name\": \"Ada\"}")
        XCTAssertEqual(r.name, "Create")
    }

    func testContinuationQueryAndName() {
        let off = (file as NSString).range(of: "GET").location
        let r = HTTPFile.request(in: file, at: off, variables: [:])!
        XCTAssertEqual(r.url, "http://localhost:8000/api/users?page=2")
        XCTAssertEqual(r.name, "List users")
        XCTAssertNil(r.body)
    }

    func testLastBlock() {
        let r = HTTPFile.request(in: file, at: (file as NSString).length - 2, variables: [:])!
        XCTAssertEqual(r.method, "DELETE")
        XCTAssertEqual(r.url, "https://example.com/x")
    }
}

final class RemoteRepoTests: XCTestCase {
    func testParseVariants() {
        XCTAssertEqual(RemoteRepo.parse("git@github.com:acme/shop.git")?.webBase, "https://github.com/acme/shop")
        XCTAssertEqual(RemoteRepo.parse("https://github.com/acme/shop.git")?.host, .github)
        XCTAssertEqual(RemoteRepo.parse("ssh://git@gitlab.acme.io:2222/team/api.git")?.webBase, "https://gitlab.acme.io/team/api")
        XCTAssertEqual(RemoteRepo.parse("https://user@gitlab.com/group/sub/proj")?.webBase, "https://gitlab.com/group/sub/proj")
        XCTAssertNil(RemoteRepo.parse("/local/path/repo"))
    }

    func testLinks() {
        let gh = RemoteRepo.parse("git@github.com:acme/shop.git")!
        XCTAssertEqual(gh.fileURL(branch: "main", relativePath: "app/User.php", line: 9), "https://github.com/acme/shop/blob/main/app/User.php#L10")
        XCTAssertEqual(gh.newPullRequestURL(branch: "feature/cart"), "https://github.com/acme/shop/compare/feature/cart?expand=1")
        let gl = RemoteRepo.parse("git@gitlab.com:team/api.git")!
        XCTAssertEqual(gl.fileURL(branch: "dev", relativePath: "src/A.php", line: nil), "https://gitlab.com/team/api/-/blob/dev/src/A.php")
        XCTAssertTrue(gl.newPullRequestURL(branch: "x").contains("merge_requests/new"))
    }
}

final class JUnitTests: XCTestCase {
    func testParsesPHPUnitJUnit() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <testsuites>
          <testsuite name="/app/phpunit.xml" tests="3" failures="1">
            <testsuite name="Unit" tests="3">
              <testsuite name="Tests\\Unit\\MathTest" file="tests/Unit/MathTest.php" tests="2">
                <testcase name="test_addition" file="tests/Unit/MathTest.php" line="9" class="Tests\\Unit\\MathTest" time="0.001"/>
                <testcase name="test_broken" file="tests/Unit/MathTest.php" line="14" class="Tests\\Unit\\MathTest" time="0.002">
                  <failure type="PHPUnit\\Framework\\ExpectationFailedException">Tests\\Unit\\MathTest::test_broken
        Failed asserting that 8 is identical to 10.

        /app/tests/Unit/MathTest.php:16</failure>
                </testcase>
              </testsuite>
              <testcase name="test_skipped" class="X" time="0"><skipped/></testcase>
            </testsuite>
          </testsuite>
        </testsuites>
        """
        let roots = JUnitParser.parse(Data(xml.utf8))
        XCTAssertEqual(roots.count, 1)
        XCTAssertEqual(roots[0].name, "Unit")
        let leaves = roots[0].leaves
        XCTAssertEqual(leaves.map(\.name), ["test_addition", "test_broken", "test_skipped"])
        XCTAssertEqual(leaves[1].status, .failed)
        XCTAssertEqual(leaves[1].message?.contains("Failed asserting"), true)
        XCTAssertEqual(leaves[2].status, .skipped)
        XCTAssertEqual(roots[0].aggregate, .failed)
        XCTAssertEqual(leaves[1].line, 14)
    }

    func testCommandBuilderPrefersPest() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: root + "/vendor/bin", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: root + "/vendor/bin/phpunit", contents: Data())
        XCTAssertEqual(TestCommandBuilder.build(root: root, file: nil, filter: "foo", python: false)?.framework, "PHPUnit")
        FileManager.default.createFile(atPath: root + "/vendor/bin/pest", contents: Data())
        let c = TestCommandBuilder.build(root: root, file: "tests/A.php", filter: "foo", python: false)!
        XCTAssertEqual(c.framework, "Pest")
        XCTAssertTrue(c.arguments.contains("--log-junit"))
        XCTAssertEqual(Array(c.arguments.suffix(3)), ["tests/A.php", "--filter", "foo"])
    }
}

final class StaticAnalysisTests: XCTestCase {
    let text = "<?php\nclass A {\n    function f(): int {\n        return 'x';\n    }\n}\n"

    func testPHPStanClassicAndNewFormats() {
        let classic = #"{"totals":{"errors":0,"file_errors":1},"files":{"/p/a.php":{"errors":1,"messages":[{"message":"Should return int","line":4,"ignorable":true,"identifier":"return.type","tip":"Fix it"}]}},"errors":[]}"#
        let d1 = StaticAnalysis.parsePHPStan(classic, file: "/p/a.php", text: text)
        XCTAssertEqual(d1.count, 1)
        XCTAssertEqual(d1[0].range.start.line, 3)
        XCTAssertEqual(d1[0].range.start.character, 8)
        XCTAssertTrue(d1[0].message.contains("Fix it") && d1[0].message.contains("return.type"))
        let newer = #"Note: something {"tool":"phpstan","result":"failed","errors":1,"error_details":{"/p/a.php":[{"line":4,"message":"Should return int","identifier":"return.type"}]}}"#
        XCTAssertEqual(StaticAnalysis.parsePHPStan(newer, file: "/p/a.php", text: text).first?.source, "phpstan")
    }

    func testPsalm() {
        let json = #"[{"severity":"error","line_from":4,"line_to":4,"type":"InvalidReturnStatement","message":"bad return","file_path":"/p/a.php","column_from":16,"column_to":19}]"#
        let d = StaticAnalysis.parsePsalm(json, text: text)
        XCTAssertEqual(d.first?.range.start, TextPosition(line: 3, character: 15))
        XCTAssertEqual(d.first?.severity, .error)
        XCTAssertTrue(d.first?.message.contains("InvalidReturnStatement") ?? false)
    }
}

final class GeneratorTests: XCTestCase {
    func testParsesMakeCommands() {
        let json = #"{"application":{"name":"Laravel"},"commands":[{"name":"migrate","description":"m"},{"name":"make:controller","description":"Create a new controller class"},{"name":"make:model","description":"Create a new Eloquent model class"}]}"#
        XCTAssertEqual(Generators.makeCommands(fromListJSON: json).map(\.name), ["make:controller", "make:model"])
    }

    func testCreatedFilesFromLaravelAndSymfonyOutput() {
        let laravel = "\n   INFO  Model [app/Models/Order.php] created successfully.  \n\n   INFO  Migration [database/migrations/2026_12_02_000000_create_orders_table.php] created successfully.\n"
        XCTAssertEqual(Generators.createdFiles(fromOutput: laravel, root: "/r"),
                       ["/r/app/Models/Order.php", "/r/database/migrations/2026_12_02_000000_create_orders_table.php"])
        let symfony = " created: src/Controller/UserController.php\n created: templates/user/index.html.twig\n\n  Success!"
        XCTAssertEqual(Set(Generators.createdFiles(fromOutput: symfony, root: "/r")),
                       ["/r/src/Controller/UserController.php", "/r/templates/user/index.html.twig"])
    }

    @MainActor func testBundledFontsRegister() {
        BundledFonts.register()
        for family in ["JetBrains Mono"] {
            XCTAssertEqual(UI.Font.make(family: family, size: 13, weight: .regular).familyName, family, family)
        }
    }

    /// The fast scoring of file paths must give the scores of the plain one, case, separators and accents included.
    func testFileQueryScoresLikeThePlainScore() {
        let paths = ["app/Models/User.php", "vendor/laravel/framework/src/Illuminate/Auth/UserProvider.php", "README.md",
                     "src/añadir/Usuario.php", "resources/views/users/index.blade.php", "Makefile", "a", "app/HTTPClient_test-case.php"]
        for q in ["user", "User", "ucp", "models/user", "idx", "ñ", "make", "a", "htcl", "zzz", "app/"] {
            let query = Fuzzy.Query(q)
            for p in paths {
                let name = (p as NSString).lastPathComponent
                var expected: Int?
                if let s = Fuzzy.score(q, name) { expected = s * 3 + (name.lowercased().hasPrefix(q.lowercased()) ? 500 : 0) }
                if q.contains("/") || expected == nil, let s = Fuzzy.score(q, p) { expected = max(expected ?? 0, s) }
                XCTAssertEqual(query.scoreFile(p), expected, "\(q) in \(p)")
            }
        }
    }

    func testWordsForCompletionKeepTheirOrderAndCase() {
        XCTAssertEqual(ProjectWindowController.words(in: "$user userName USERS us user usuário, users2; user_id userName", startingWith: "user"),
                       ["userName", "USERS", "users2", "user_id"])
        XCTAssertEqual(ProjectWindowController.words(in: "$total = $tot + total", startingWith: "$to"), ["$total", "$tot"])
    }

    @MainActor func testFileListFollowsFilesWithoutWalkingAgain() async throws {
        let dir = canonicalPath(NSTemporaryDirectory() + "filelist-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(atPath: dir + "/src/old", withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: dir) }
        for f in ["src/a.php", "src/old/b.php"] { try "x".write(toFile: dir + "/" + f, atomically: true, encoding: .utf8) }
        let ctx = WorktreeContext(path: dir, title: "t", settings: AppSettings(), projectSettings: ProjectSettings(),
                                  cacheDirectory: URL(fileURLWithPath: dir + "/.cache"))
        let first = await ctx.fileList(excluded: [".cache"])
        XCTAssertEqual(first, ["src/a.php", "src/old/b.php"])

        // Not reported yet, so a list that is still the one in memory does not know it.
        try "x".write(toFile: dir + "/unreported.txt", atomically: true, encoding: .utf8)
        try "y".write(toFile: dir + "/src/a.php", atomically: true, encoding: .utf8)
        try "x".write(toFile: dir + "/src/c.php", atomically: true, encoding: .utf8)
        ctx.updateFileList(FileChanges([dir + "/src/a.php", dir + "/src/c.php", dir + "/src/.c.tmp"]))
        let second = await ctx.fileList(excluded: [".cache"])
        XCTAssertEqual(second, ["src/a.php", "src/old/b.php", "src/c.php"])

        // A folder that went takes its files with it.
        try fm.removeItem(atPath: dir + "/src/old")
        ctx.updateFileList(FileChanges([dir + "/src/old"]))
        let third = await ctx.fileList(excluded: [".cache"])
        XCTAssertEqual(third, ["src/a.php", "src/c.php", "unreported.txt"])
    }
}
