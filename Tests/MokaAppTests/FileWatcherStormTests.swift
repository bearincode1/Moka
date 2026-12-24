import XCTest
import AppKit
import MokaCore
@testable import MokaApp

@MainActor
final class FileWatcherStormTests: XCTestCase {
    func testBuildOutputAndExcludedFoldersAreIgnored() {
        let root = "/p", ex: Set<String> = ["vendor", "var/cache"]
        XCTAssertTrue(ProjectWindowController.isIgnoredChange("/p/.build/index-build/x/y.o", root: root, excluded: ex))
        XCTAssertTrue(ProjectWindowController.isIgnoredChange("/p/.swiftpm/a", root: root, excluded: ex))
        XCTAssertTrue(ProjectWindowController.isIgnoredChange("/p/vendor/lib/a.php", root: root, excluded: ex))
        XCTAssertTrue(ProjectWindowController.isIgnoredChange("/p/var/cache/prod/x", root: root, excluded: ex))
        XCTAssertFalse(ProjectWindowController.isIgnoredChange("/p/src/a.swift", root: root, excluded: ex))
        XCTAssertFalse(ProjectWindowController.isIgnoredChange("/p/vendorish/a.php", root: root, excluded: ex))
        XCTAssertFalse(ProjectWindowController.isIgnoredChange("/elsewhere/.build/a", root: root, excluded: ex))
    }

    func testDeepEventDoesNotLoadUnexpandedFolders() throws {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("moka-storm-\(UUID().uuidString)")
        let deep = (dir as NSString).appendingPathComponent("a/b/c/d")
        try FileManager.default.createDirectory(atPath: deep, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let tree = FileTreeView(frame: .zero)
        tree.setRoot(path: canonicalPath(dir), title: "t", excluded: [], expanded: [])
        let root = canonicalPath(dir)
        XCTAssertNil(tree.loadedNode(path: root + "/a/b"), "precondition: b not loaded")
        tree.refresh(changedPaths: [root + "/a/b/c/d/file.txt"])
        XCTAssertNil(tree.loadedNode(path: root + "/a/b"), "a refresh must not load unexpanded folders")
    }

    /// Leaving a worktree stops its watcher; coming back must bring what an agent did there meanwhile.
    func testAWatcherPicksUpWhereAnotherStopped() async throws {
        let made = NSTemporaryDirectory() + "moka-replay-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        let dir = canonicalPath(made)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let first = FileWatcher(path: dir, latency: 0.05) { _ in }
        try await Task.sleep(nanoseconds: 300_000_000)
        first.stop()
        let left = first.lastEvent
        try "x".write(toFile: dir + "/written-meanwhile.php", atomically: false, encoding: .utf8)
        try await Task.sleep(nanoseconds: 300_000_000)
        var seen: [String] = []
        let second = FileWatcher(path: dir, since: left, latency: 0.05) { seen += $0.paths }
        defer { second.stop() }
        // `lastEvent` stays where it was until the whole history has been gone through.
        try await wait(30) { seen.contains { $0.hasSuffix("written-meanwhile.php") } && second.lastEvent > left }
        XCTAssertTrue(seen.contains { $0.hasSuffix(dir + "/written-meanwhile.php") }, "\(seen)")
        XCTAssertGreaterThan(second.lastEvent, left)
        XCTAssertFalse(seen.contains { $0.isEmpty || $0 == "/" }, "the end-of-history mark is not a change")
    }

    private func folder(_ name: String) throws -> String {
        let made = NSTemporaryDirectory() + "moka-\(name)-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        return String(cString: realpath(made, nil))   // as the events name it
    }
    private func write(_ files: Range<Int>, in dir: String) throws {
        for i in files { try Data("x".utf8).write(to: URL(fileURLWithPath: "\(dir)/f\(i).php")) }
    }
    private func wait(_ seconds: Double = 10, _ done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    /// Only a folder that was moved or cloned into place has to be looked into: one that was made has an event for each file.
    func testTellsWhichFoldersCameWhole() async throws {
        let dir = try folder("whole"), away = try folder("away")
        defer { for d in [dir, away] { try? FileManager.default.removeItem(atPath: d) } }
        try FileManager.default.createDirectory(atPath: away + "/moved", withIntermediateDirectories: true)
        try write(0..<1, in: away + "/moved")
        try await Task.sleep(nanoseconds: 300_000_000)
        var paths = Set<String>(), whole = Set<String>()
        let watcher = FileWatcher(path: dir, latency: 0.05) { paths.formUnion($0.paths); whole.formUnion($0.whole) }
        defer { watcher.stop() }
        try FileManager.default.createDirectory(atPath: dir + "/made", withIntermediateDirectories: true)
        try write(0..<1, in: dir + "/made")
        try FileManager.default.moveItem(atPath: away + "/moved", toPath: dir + "/moved")
        try await wait { paths.contains(dir + "/moved") && paths.contains(dir + "/made/f0.php") }
        XCTAssertTrue(paths.isSuperset(of: [dir + "/made", dir + "/made/f0.php", dir + "/moved"]), "\(paths)")
        XCTAssertEqual(whole, [dir + "/moved"])
    }

    /// Left again before it had caught up: what it did not get to is still to be told.
    func testLeavingWhileCatchingUpLosesNothing() async throws {
        let dir = try folder("again")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let first = FileWatcher(path: dir, latency: 0.05) { _ in }
        try await Task.sleep(nanoseconds: 300_000_000)
        first.stop()
        try write(0..<800, in: dir)
        try await Task.sleep(nanoseconds: 500_000_000)
        var seen = Set<String>()
        let second = FileWatcher(path: dir, since: first.lastEvent, latency: 0.05) { seen.formUnion($0.paths) }
        try await wait { !seen.isEmpty }
        second.stop()
        let third = FileWatcher(path: dir, since: second.lastEvent, latency: 0.05) { seen.formUnion($0.paths) }
        defer { third.stop() }
        try await wait(30) { seen.count >= 800 && third.lastEvent > first.lastEvent }
        XCTAssertEqual((0..<800).count { !seen.contains("\(dir)/f\($0).php") }, 0)
        XCTAssertGreaterThan(third.lastEvent, first.lastEvent)
    }

    /// Hours of history take seconds to go through, and what is written now does not wait for it.
    func testWhatChangesNowDoesNotWaitForTheHistory() async throws {
        let dir = try folder("now")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let now = FileWatcher(path: dir, latency: 0.05) { _ in }.lastEvent
        var seen = Set<String>()
        let watcher = FileWatcher(path: dir, since: now > 200_000_000 ? now - 200_000_000 : 1, latency: 0.05) { seen.formUnion($0.paths) }
        defer { watcher.stop() }
        try await Task.sleep(nanoseconds: 300_000_000)
        let start = Date()
        try write(0..<1, in: dir)
        try await wait(60) { seen.contains(dir + "/f0.php") }
        XCTAssertTrue(watcher.isCatchingUp || Date().timeIntervalSince(start) < 1, "\(Date().timeIntervalSince(start)) s")
    }

    /// The app busy with something else for a moment is no reason to lose what is written meanwhile.
    func testNothingIsLostWhileTheAppIsBusy() async throws {
        let dir = try folder("busy")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var seen = Set<String>(), missed = false
        let watcher = FileWatcher(path: dir, latency: 0.05) { seen.formUnion($0.paths); missed = missed || !$0.unlisted.isEmpty }
        defer { watcher.stop() }
        try await Task.sleep(nanoseconds: 300_000_000)
        let written = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            for i in 0..<5000 { try? Data("x".utf8).write(to: URL(fileURLWithPath: "\(dir)/f\(i).php")) }
            written.signal()
        }
        written.wait()
        Thread.sleep(forTimeInterval: 1.5)
        try await wait { (0..<5000).allSatisfy { seen.contains("\(dir)/f\($0).php") } || missed }
        XCTAssertEqual((0..<5000).count { !seen.contains("\(dir)/f\($0).php") }, 0)
        XCTAssertFalse(missed)
    }
}
