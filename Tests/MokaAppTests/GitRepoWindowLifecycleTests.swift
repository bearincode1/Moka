import XCTest
import AppKit
@testable import MokaApp
import MokaCore

/// Windows on git repositories, one after another in one test process, with the default plugins (Agents included).
/// A start-up task used to leave xctest's main thread inside a finished Swift task, and the next window test aborted
/// the whole process ("freed pointer was not the last allocation").
@MainActor
final class GitRepoWindowLifecycleTests: XCTestCase {
    private var root = ""
    private var storeDir: URL!
    private var controllers: [ProjectWindowController] = []

    override func setUp() async throws {
        root = canonicalPath(NSTemporaryDirectory() + "git-window-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        storeDir = URL(fileURLWithPath: root + "-store", isDirectory: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["init", "-q"]
        p.currentDirectoryURL = URL(fileURLWithPath: root)
        try p.run(); p.waitUntilExit()
        try "one\n".write(toFile: root + "/a.txt", atomically: true, encoding: .utf8)
    }

    override func tearDown() async throws {
        for c in controllers {
            for key in [c.leftToolKey, c.rightToolKey] { UserDefaults.standard.removeObject(forKey: key) }
            c.close()
        }
        controllers = []
        try? FileManager.default.removeItem(atPath: root)
        try? FileManager.default.removeItem(at: storeDir)
    }

    private func openWindow(at path: String? = nil) async -> ProjectWindowController {
        let environment = AppEnvironment(store: ProjectStore(baseURL: storeDir.appendingPathComponent("app-data")))
        let c = ProjectWindowController(project: ProjectRecord(name: "git-window", rootPath: path ?? root), environment: environment)
        controllers.append(c)
        await c.bootstrapTask?.value
        return c
    }

    private func hasNewSession(_ c: ProjectWindowController) -> Bool {
        c.window?.toolbar?.items.contains { $0.itemIdentifier == ProjectWindowController.newSessionItemID } ?? false
    }

    /// Each window's toolbar shows its own project's items: New Session ▾ only where Agents can run (a git repository).
    func testOpenWindowsKeepTheirOwnToolbars() async throws {
        let plain = canonicalPath(NSTemporaryDirectory() + "plain-window-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: plain) }
        let repoWindow = await openWindow()
        try XCTSkipUnless(repoWindow.agentsEnabled, "the agents plugin is switched off")
        XCTAssertTrue(hasNewSession(repoWindow))
        let plainWindow = await openWindow(at: plain)
        XCTAssertFalse(hasNewSession(plainWindow), "no repository, no New Session")
        XCTAssertTrue(hasNewSession(repoWindow), "the other window keeps its own")
        let secondRepoWindow = await openWindow()
        XCTAssertTrue(hasNewSession(secondRepoWindow))
        XCTAssertFalse(hasNewSession(plainWindow))
    }

    func testFirstWindowOnARepository() async throws {
        let c = await openWindow()
        XCTAssertNotNil(c.repository)
    }

    func testSecondWindowOnARepository() async throws {
        let c = await openWindow()
        XCTAssertNotNil(c.repository)
    }
}
