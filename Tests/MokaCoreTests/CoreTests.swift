import XCTest
@testable import MokaCore

final class CoreTests: XCTestCase {
    func testShellDisablesOptionalLocksOnlyForGit() {
        XCTAssertEqual(Shell.environment(for: "/usr/bin/git")["GIT_OPTIONAL_LOCKS"], "0")
        XCTAssertEqual(Shell.environment(for: "/bin/ls")["GIT_OPTIONAL_LOCKS"], Shell.environment["GIT_OPTIONAL_LOCKS"])
    }

    func testLanguageDetection() {
        XCTAssertEqual(Language.detect(path: "/a/resources/views/x.blade.php"), .blade)
        XCTAssertEqual(Language.detect(path: "/a/templates/base.html.twig"), .twig)
        XCTAssertEqual(Language.detect(path: "/a/src/Kernel.php"), .php)
        XCTAssertEqual(Language.detect(path: "/a/.env.local"), .shell)
        XCTAssertEqual(Language.detect(path: "/a/x.tsx"), .typescript)
        XCTAssertEqual(Language.detect(path: "/a/x.py"), .python)
        XCTAssertEqual(Language.detect(path: "/a/README"), .plain)
    }

    func testOffsetPositionRoundTrip() {
        let s = "ab\ncdé\n\nxyz"
        for off in 0...(s as NSString).length {
            XCTAssertEqual(s.utf16Offset(of: s.position(ofUTF16Offset: off)), off)
        }
        XCTAssertEqual(s.position(ofUTF16Offset: 4), TextPosition(line: 1, character: 1))
        // Clamps past end of line.
        XCTAssertEqual(s.utf16Offset(of: TextPosition(line: 0, character: 99)), 2)
    }

    func testCanonicalPathResolvesSymlinks() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let link = dir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dir)
        XCTAssertEqual(canonicalPath(link.path + "/"), canonicalPath(dir.path))
        XCTAssertEqual(canonicalPath(dir.path + "/./x/.."), canonicalPath(dir.path))
    }

    func testSettingsTolerantDecoding() throws {
        let old = #"{"fontSize": 15, "enabledPlugins": ["phpIntelligence"], "someFutureKey": 1}"#
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(old.utf8))
        XCTAssertEqual(s.fontSize, 15)
        XCTAssertEqual(s.enabledPlugins, [.phpIntelligence, .agents, .swiftIntelligence, .codeReview, .taskManager, .gitBlame])   // Default-on plugins migrate older settings once.
        XCTAssertTrue(s.autoSave)          // default for missing key
        XCTAssertEqual(s.phpServer, .intelephense)
    }

    func testProjectStoreRecentsAndState() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ProjectStore(baseURL: base)
        let r = store.touchProject(path: NSTemporaryDirectory())
        XCTAssertEqual(store.recentProjects().count, 1)
        _ = store.touchProject(path: NSTemporaryDirectory())
        XCTAssertEqual(store.recentProjects().count, 1, "same folder must not duplicate")
        var st = ProjectState()
        st.activeWorktreePath = "/x"
        st.worktrees["/x"] = { var w = WorktreeState(); w.openFiles = ["/x/a.php"]; return w }()
        store.saveState(st, for: r)
        XCTAssertEqual(store.loadState(for: r), st)
    }

    /// A command line past ARG_MAX, or a missing working folder, made Foundation raise an Objective-C exception that
    /// aborted the app (Finish → push in a repository with many server refs). Both must be ordinary Swift errors.
    func testShellThrowsInsteadOfCrashingOnTooLongCommandOrMissingFolder() async {
        let many = Array(repeating: String(repeating: "a", count: 40), count: 40_000)
        do { _ = try await Shell.run("echo", many); XCTFail("expected a launch error") }
        catch { XCTAssertTrue("\(error)".contains("launchFailed"), "\(error)") }
        do { _ = try await Shell.run("echo", Array(repeating: "a", count: 5000)); XCTFail("expected a launch error") }   // short, but over NSTask's 4096
        catch { XCTAssertTrue("\(error)".contains("launchFailed"), "\(error)") }
        let fits = try? await Shell.run("echo", Array(repeating: "a", count: 4000))
        XCTAssertEqual(fits?.succeeded, true)
        do { _ = try await Shell.run("echo", ["x"], cwd: "/nonexistent-\(UUID().uuidString)"); XCTFail("expected a launch error") }
        catch { XCTAssertTrue("\(error)".contains("launchFailed"), "\(error)") }
    }

    func testShellPassesLongInputOnStdin() async throws {
        let lines = (0..<40_000).map { _ in String(repeating: "b", count: 40) }
        let out = try await Shell.output("wc", ["-l"], stdin: lines.joined(separator: "\n") + "\n")
        XCTAssertEqual(out.trimmingCharacters(in: .whitespacesAndNewlines), "40000")
    }

    func testShellRunsWithoutShellInterpolation() async throws {
        let r = try await Shell.run("echo", ["$HOME; rm -rf /"])
        XCTAssertEqual(r.stdout.trimmingCharacters(in: .newlines), "$HOME; rm -rf /")
    }
}
