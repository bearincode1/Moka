import XCTest
@testable import MokaCore

final class TestCommandDetectorTests: XCTestCase {
    private func project(_ files: [String: String]) throws -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("detect-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.path
    }

    private func suggest(_ files: [String: String]) throws -> String? { TestCommandDetector.suggest(root: try project(files)) }

    func testEachKindOfProject() throws {
        XCTAssertEqual(try suggest(["Makefile": "build:\n\tcc\n\ntest: build\n\t./run\n"]), "make test")
        XCTAssertEqual(try suggest(["Package.swift": "// swift-tools-version:5.9"]), "swift build && swift test")
        XCTAssertEqual(try suggest(["package.json": #"{"scripts":{"test":"jest"}}"#]), "npm test")
        XCTAssertEqual(try suggest(["package.json": #"{"scripts":{"test":"jest"}}"#, "pnpm-lock.yaml": ""]), "pnpm test")
        XCTAssertEqual(try suggest(["package.json": #"{"scripts":{"test":"jest"}}"#, "yarn.lock": ""]), "yarn test")
        XCTAssertEqual(try suggest(["vendor/bin/pest": "", "vendor/bin/phpunit": ""]), "vendor/bin/pest")
        XCTAssertEqual(try suggest(["vendor/bin/phpunit": ""]), "vendor/bin/phpunit")
        XCTAssertEqual(try suggest(["pytest.ini": "[pytest]"]), "pytest")
        XCTAssertEqual(try suggest(["pyproject.toml": "[tool.pytest.ini_options]\naddopts = \"-q\""]), "pytest")
        XCTAssertEqual(try suggest(["setup.cfg": "[tool:pytest]\n"]), "pytest")
        XCTAssertEqual(try suggest(["tox.ini": "[pytest]\n"]), "pytest")
        XCTAssertEqual(try suggest(["Cargo.toml": "[package]"]), "cargo test")
        XCTAssertEqual(try suggest(["go.mod": "module x"]), "go test ./...")
    }

    func testNothingToSuggest() throws {
        XCTAssertNil(try suggest([:]))
        XCTAssertNil(try suggest(["package.json": #"{"scripts":{"build":"tsc"}}"#]), "no test script")
        XCTAssertNil(try suggest(["Makefile": "build:\n\tcc\n"]), "no test target")
        XCTAssertNil(try suggest(["pyproject.toml": "[project]\nname = \"x\""]), "no pytest configuration")
    }

    func testAMakefileTestTargetWinsOverTheToolchain() throws {
        XCTAssertEqual(try suggest(["Makefile": "test:\n\tswift test\n", "Package.swift": ""]), "make test")
    }
}
