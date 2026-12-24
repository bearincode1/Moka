import XCTest
import AppKit
@testable import MokaCore

/// Work that must not go on when nobody can see it or waits for it any more.
final class BackgroundWorkTests: XCTestCase {
    @MainActor private final class Panel: NSView {
        lazy var onScreen = OnScreenWork(self)
        var refreshes: [String] = []
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); onScreen.viewChanged() }
        override func viewDidUnhide() { super.viewDidUnhide(); onScreen.viewChanged() }
        func refresh(_ why: String) { onScreen.run { [weak self] in self?.refreshes.append(why) } }
    }

    @MainActor func testARefreshOffScreenWaitsForThePanelToComeBack() {
        let panel = Panel(), dock = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        panel.refresh("set up")
        XCTAssertEqual(panel.refreshes, ["set up"], "never in a window: at once")

        let window = NSWindow(contentRect: dock.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = dock
        dock.addSubview(panel)
        panel.refresh("shown")
        XCTAssertEqual(panel.refreshes, ["set up", "shown"])

        panel.removeFromSuperview()
        panel.refresh("away 1"); panel.refresh("away 2")
        XCTAssertEqual(panel.refreshes.count, 2)
        dock.addSubview(panel)
        XCTAssertEqual(panel.refreshes, ["set up", "shown", "away 2"], "once, however many were asked for")

        dock.isHidden = true
        panel.refresh("hidden")
        XCTAssertEqual(panel.refreshes.count, 3)
        dock.isHidden = false
        XCTAssertEqual(panel.refreshes.last, "hidden")
    }

    func testACancelledSearchStopsItsProgram() async throws {
        let task = Task { try await Shell.run("/bin/sleep", ["20"], stopsOnCancel: true) }
        try await Task.sleep(nanoseconds: 200_000_000)
        let start = Date()
        task.cancel()
        let result = try await task.value
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertFalse(result.succeeded)
    }

    func testCancellingLeavesOtherProgramsAlone() async throws {
        let task = Task { try await Shell.run("/bin/sh", ["-c", "sleep 1; echo done"]) }
        try await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        let result = try await task.value
        XCTAssertEqual(result.stdout, "done\n", "a commit must finish even when its panel is gone")
    }

    func testOutputLimitEndsAnEndlessProgram() async throws {
        let result = try await Shell.run("/usr/bin/yes", ["moka"], outputLimit: 100_000)
        XCTAssertGreaterThanOrEqual(result.stdout.utf8.count, 100_000)
        XCTAssertLessThan(result.stdout.utf8.count, 400_000)
    }

    func testFontsAreMatchedOnce() {
        XCTAssertTrue(UI.Font.make(family: "Helvetica", size: 12, weight: .regular) === UI.Font.make(family: "Helvetica", size: 12, weight: .regular))
        XCTAssertNotEqual(UI.Font.make(family: "Helvetica", size: 12, weight: .bold), UI.Font.make(family: "Helvetica", size: 12, weight: .regular))
        XCTAssertNotEqual(UI.Font.make(family: nil, size: 12, weight: .regular, monospacedFallback: true), UI.Font.make(family: nil, size: 12, weight: .regular))
    }

    /// A worktree and a submodule have a `.git` file, not a folder: leaving it out must not leave out its neighbours.
    func testTheWalkLeavesOutOnlyWhatIsExcluded() throws {
        let fm = FileManager.default
        let dir = NSTemporaryDirectory() + "walk-\(UUID().uuidString)"
        defer { try? fm.removeItem(atPath: dir) }
        for d in ["lib/.hidden", "node_modules/x", "var/cache", "var/log"] { try fm.createDirectory(atPath: dir + "/" + d, withIntermediateDirectories: true) }
        for f in ["lib/.git", "lib/a.swift", "lib/.hidden/b", "z", "node_modules/x/i.js", "var/cache/c", "var/log/l"] {
            try "x".write(toFile: dir + "/" + f, atomically: true, encoding: .utf8)
        }
        try fm.createSymbolicLink(atPath: dir + "/loop", withDestinationPath: dir)
        var found: Set<String> = []
        FileWalk.files(in: dir, excluded: [".git", "node_modules", "var/cache"]) { found.insert($0); return true }
        XCTAssertEqual(found, ["lib/a.swift", "lib/.hidden/b", "z", "var/log/l"])
        var visited = 0
        FileWalk.files(in: dir, excluded: []) { _ in visited += 1; return visited < 2 }
        XCTAssertEqual(visited, 2)
    }

    /// "var/cache" is left out by its place in the project, wherever the walk starts.
    func testTheWalkOfAFolderInsideTheProject() throws {
        let dir = NSTemporaryDirectory() + "walk-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        for d in ["var/cache", "var/var/cache"] { try FileManager.default.createDirectory(atPath: dir + "/" + d, withIntermediateDirectories: true) }
        for f in ["var/cache/c", "var/l", "var/var/cache/d"] { try "x".write(toFile: dir + "/" + f, atomically: true, encoding: .utf8) }
        var found: Set<String> = []
        FileWalk.files(in: dir + "/var", base: "var/", excluded: ["var/cache"]) { found.insert($0); return true }
        XCTAssertEqual(found, ["l", "var/cache/d"])
    }

    /// Started from the Finder, an app does not have the folders a login shell adds: Node's, from nvm, fnm or mise.
    func testFoldersOfTheLoginShell() throws {
        let dir = NSTemporaryDirectory() + "login-\(UUID().uuidString)", tool = "moka-tool-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(toFile: dir + "/" + tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir + "/" + tool)
        let before = Shell.userPath
        XCTAssertNil(Shell.which(tool))
        XCTAssertTrue(Shell.add(loginPath: dir + ":/usr/bin::relative"))
        XCTAssertEqual(Shell.which(tool), dir + "/" + tool)
        XCTAssertEqual(Shell.userPath, before + ":" + dir, "after the others, so nothing found until now changes")
        XCTAssertEqual(Shell.environment["PATH"], Shell.userPath)
        XCTAssertFalse(Shell.add(loginPath: dir + ":/usr/bin"))
    }
}
