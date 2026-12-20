import XCTest
import AppKit
@testable import MokaApp
import MokaCore
@testable import MokaCodeReview
import MokaReview

@MainActor
final class CodeReviewIntegrationTests: XCTestCase {
    func testReviewWorkspacePreservesEditorsAndDocksAcrossToolTransitions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("moka-review-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let project = ProjectRecord(name: "Review workspace", rootPath: root.path)
        let appData = URL(fileURLWithPath: root.path + "-app-data")
        let environment = AppEnvironment(store: ProjectStore(baseURL: appData))
        let controller = ProjectWindowController(project: project, environment: environment)
        defer {
            controller.close()
            UserDefaults.standard.removeObject(forKey: controller.leftToolKey)
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: appData)
        }
        let window = try XCTUnwrap(controller.window)
        let content = try XCTUnwrap(window.contentView)
        for _ in 0..<100 where controller.current == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let context = try XCTUnwrap(controller.current)
        let first = root.appendingPathComponent("first.txt")
        let second = root.appendingPathComponent("second.txt")
        try "first\nsecond\n".write(to: first, atomically: true, encoding: .utf8)
        try "other".write(to: second, atomically: true, encoding: .utf8)
        controller.openFile(first.path)
        controller.openFile(second.path)
        controller.splitRight(nil)
        controller.showTool(.find)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        content.layoutSubtreeIfNeeded()
        let tabs = context.documents.map(\.path)
        let panes = context.pane
        XCTAssertEqual(Set(panes.values), [0, 1])
        XCTAssertFalse(controller.bottomDock.isHidden)
        let dockHeight = controller.bottomDock.frame.height
        let dockWidth = controller.leftDock.frame.width
        XCTAssertGreaterThan(dockHeight, 0)
        XCTAssertGreaterThan(dockWidth, 0)

        let stripes = controller.leftStripe.subviews.compactMap { $0 as? NSStackView }
            .flatMap(\.arrangedSubviews).compactMap { $0 as? StripeButton }
        func assertWorkspace(_ tool: StatusBar.Tool?, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(controller.mainSplit.isHidden, tool != nil, file: file, line: line)
            if let tool {
                XCTAssertEqual(controller.visibleTool(at: .left), tool, file: file, line: line)
                XCTAssertEqual(stripes.filter(\.isActiveTool).map(\.tool), [tool], file: file, line: line)
            } else {
                XCTAssertEqual(controller.visibleTool(at: .bottom), .find, file: file, line: line)
                XCTAssertTrue(stripes.contains { $0.tool == .find && $0.isActiveTool }, file: file, line: line)
                XCTAssertFalse(stripes.contains { [.review, .taskManager].contains($0.tool) && $0.isActiveTool },
                               file: file, line: line)
            }
        }

        controller.showTool(.review)
        let panel = try XCTUnwrap(controller.reviewPanel)
        assertWorkspace(.review)
        window.setContentSize(NSSize(width: 1150, height: 760))
        content.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.frame, controller.mainSplit.frame)
        controller.showTool(.taskManager)
        content.layoutSubtreeIfNeeded()
        assertWorkspace(.taskManager)
        XCTAssertNil(panel.superview)
        XCTAssertEqual(controller.taskManagerController?.panel.frame, controller.mainSplit.frame)

        controller.showTool(.review)
        assertWorkspace(.review)
        XCTAssertTrue(controller.reviewPanel === panel)
        panel.onOpenReviewFile?(first.path, 2, "")
        assertWorkspace(nil)
        XCTAssertEqual(context.activeDocument?.path, canonicalPath(first.path))
        XCTAssertEqual(context.activeDocument?.editor.selectedRange.location, "first\n".utf16.count)
        XCTAssertEqual(context.documents.map(\.path), tabs)
        XCTAssertEqual(context.pane, panes)
        XCTAssertFalse(controller.editorArea2.isHidden)
        XCTAssertFalse(controller.bottomDock.isHidden)
        XCTAssertEqual(controller.bottomDock.frame.height, dockHeight, accuracy: 1)
        XCTAssertEqual(controller.leftDock.frame.width, dockWidth, accuracy: 1)

        controller.showTool(.review)
        XCTAssertTrue(controller.reviewPanel === panel)
        panel.onOpenFile?(second.path, 0)
        assertWorkspace(nil)
        XCTAssertEqual(context.activeDocument?.path, canonicalPath(second.path))

        controller.toggleTool(.review)
        assertWorkspace(.review)
        controller.toggleTool(.review)
        assertWorkspace(nil)

        controller.showTool(.review)
        controller.projectSettings.disabledPlugins.insert(.codeReview)
        controller.codeReviewSettingsChanged()
        assertWorkspace(nil)
        XCTAssertTrue(controller.leftStripe.isToolHidden(.review))
        XCTAssertNil(panel.superview)
        XCTAssertNil(controller.reviewPanel)
    }

    func testOpeningAStoredFindingKeepsTheSelectedReview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("moka-review-finding-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let project = ProjectRecord(name: "Review finding", rootPath: root.path)
        defer { try? FileManager.default.removeItem(at: root) }

        func git(_ args: String...) async throws -> String {
            try await Shell.output("git", args, cwd: root.path).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try await git("init", "-b", "main")
        _ = try await git("remote", "add", "origin", ".")
        let path = root.appendingPathComponent("file.txt")
        try "first\noriginal\n".write(to: path, atomically: true, encoding: .utf8)
        _ = try await git("add", "file.txt")
        _ = try await git("-c", "user.name=Review Test", "-c", "user.email=review@example.test", "commit", "-m", "Base")
        let base = try await git("rev-parse", "HEAD")
        _ = try await git("checkout", "-b", "feature")
        try "first\nchanged\n".write(to: path, atomically: true, encoding: .utf8)
        _ = try await git("add", "file.txt")
        _ = try await git("-c", "user.name=Review Test", "-c", "user.email=review@example.test", "commit", "-m", "Change")
        let head = try await git("rev-parse", "HEAD")

        let appData = URL(fileURLWithPath: root.path + "-app-data")
        let environment = AppEnvironment(store: ProjectStore(baseURL: appData))
        let controller = ProjectWindowController(project: project, environment: environment)
        let scratch = controller.reviewWorktreeRoot
        defer {
            controller.reviewPanel?.closeReviewWorkspace()
            controller.close()
            UserDefaults.standard.removeObject(forKey: controller.leftToolKey)
            try? FileManager.default.removeItem(atPath: scratch)
            try? FileManager.default.removeItem(at: appData)
        }
        let finding = ReviewFinding(id: "finding", file: "file.txt", line: 2, title: "Check change", comment: "Check",
                                    rationale: "", nextAction: "", severity: .high, category: .security, anchored: true)
        let review = StoredReview(key: "github|1", provider: "github", number: 1, headSHA: head, baseSHA: base,
                                  summary: ReviewSummary(), risk: 0, riskRationale: "", findings: [finding],
                                  coverage: .init(totalFiles: 1, reviewedFiles: 1),
                                  stats: .init(files: 1, additions: 1, deletions: 1, testFiles: 0),
                                  run: .init(runID: "test", profileID: "test", profileName: "Test", startedAt: Date(),
                                             completedAt: Date(), batchCount: 1, contextMode: "", inputCharacters: 0),
                                  ciStatus: nil)
        try ReviewStore(directory: controller.reviewStoreDirectory).save(review)

        for _ in 0..<200 where controller.current == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let original = try XCTUnwrap(controller.current)
        controller.showTool(.review)
        let panel = try XCTUnwrap(controller.reviewPanel)
        panel.useBackend(FindingReviewBackend(base: base, head: head))
        for _ in 0..<200 where !panel.automationState().contains("requests=1") {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        panel.selectRequest(at: 0)
        for _ in 0..<200 where !panel.automationState().contains("diffFiles=1") {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(panel.automationState().contains("diffFiles=1"))
        XCTAssertEqual(panel.findings(forFile: finding.file).map(\.id), [finding.id])

        controller.showTool(.taskManager)
        controller.showTool(.review)
        XCTAssertTrue(panel.automationState().contains("selected=#1 Check change"))

        panel.navigate(.nextFinding)
        for _ in 0..<200 where controller.current === original {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(controller.isReviewWorktree(controller.current.path))
        XCTAssertEqual(controller.current.activeDocument?.editor.selectedRange.location, "first\n".utf16.count)
        XCTAssertFalse(controller.mainSplit.isHidden)

        controller.showTool(.review)
        XCTAssertTrue(panel.automationState().contains("selected=#1 Check change"))
        controller.projectSettings.disabledPlugins.insert(.codeReview)
        controller.codeReviewSettingsChanged()
        XCTAssertTrue(controller.current === original)
        XCTAssertFalse(controller.mainSplit.isHidden)
        XCTAssertNil(controller.reviewPanel)
    }

    func testPluginDisabledHidesReview() {
        var app = AppSettings()
        var project = ProjectSettings()
        XCTAssertTrue(ProjectWindowController.codeReviewEnabled(settings: app, projectSettings: project))

        project.disabledPlugins = [.codeReview]
        XCTAssertFalse(ProjectWindowController.codeReviewEnabled(settings: app, projectSettings: project))
        project.disabledPlugins = []
        app.enabledPlugins.remove(.codeReview)
        XCTAssertFalse(ProjectWindowController.codeReviewEnabled(settings: app, projectSettings: project))

        let stripe = ToolStripe(top: [.review, .project], bottom: [], edge: .minX)
        XCTAssertFalse(stripe.isToolHidden(.review))
        stripe.setHidden(.review, true)
        XCTAssertTrue(stripe.isToolHidden(.review))
        XCTAssertFalse(stripe.isToolHidden(.project))
        XCTAssertEqual(StatusBar.Tool.review.anchor, .left)
        XCTAssertEqual(StatusBar.Tool.review.shortcutHint, "⌃⌘P")
    }

    func testPluginIsOnByDefaultAndMigratesOldSettings() throws {
        XCTAssertTrue(PluginID.defaultEnabled.contains(.codeReview))
        XCTAssertEqual(PluginID.codeReview.title, "Code Review")
        let old = #"{"enabledPlugins": ["phpIntelligence"], "someFutureKey": 1}"#
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(old.utf8))
        XCTAssertTrue(s.enabledPlugins.contains(.codeReview))
        XCTAssertNil(s.reviewAgentProfileID)
        XCTAssertTrue(s.codeReviewPluginMigrated)
    }

    func testReviewWorktreesAreRecognised() {
        let id = UUID()
        let root = ReviewEngine.defaultWorktreeRoot.appendingPathComponent(id.uuidString, isDirectory: true).path
        XCTAssertTrue(ProjectWindowController.isReviewWorktree(root + "/pr-12-abcdef12/src/a.php", projectID: id))
        XCTAssertFalse(ProjectWindowController.isReviewWorktree(root, projectID: id))
        XCTAssertFalse(ProjectWindowController.isReviewWorktree("/Users/me/project/src/a.php", projectID: id))
    }

    func testBannerIsHiddenUntilAReviewWorktreeIsActive() {
        let id = UUID()
        let root = ReviewEngine.defaultWorktreeRoot.appendingPathComponent(id.uuidString, isDirectory: true).path
        XCTAssertFalse(ProjectWindowController.shouldShowReviewBanner(activeWorktree: nil, enabled: true, projectID: id))
        XCTAssertFalse(ProjectWindowController.shouldShowReviewBanner(activeWorktree: "", enabled: true, projectID: id))
        XCTAssertFalse(ProjectWindowController.shouldShowReviewBanner(activeWorktree: "/Users/me/project", enabled: true, projectID: id))
        XCTAssertFalse(ProjectWindowController.shouldShowReviewBanner(activeWorktree: root + "/pr-1-abcdef12", enabled: false, projectID: id))
        XCTAssertTrue(ProjectWindowController.shouldShowReviewBanner(activeWorktree: root + "/pr-1-abcdef12", enabled: true, projectID: id))
    }

    func testInlineCardButtonsSendTheirStatus() {
        _ = NSApplication.shared   // performClick sends through NSApp, which is nil when this test runs alone
        let finding = ReviewFinding(id: "f1", file: "src/a.php", line: 3, title: "T", comment: "C", rationale: "",
                                    nextAction: "", severity: .high, category: .security, anchored: true)
        var received: FindingStatus?
        let card = ReviewCards.inline(finding: finding, file: nil, stale: true, width: 420,
                                      onStatus: { received = $0 }, onEdit: {})
        func buttons(_ view: NSView) -> [NSButton] {
            (view as? NSButton).map { [$0] } ?? [] + view.subviews.flatMap { buttons($0) }
        }
        let all = buttons(card).filter { !($0 is ToolbarIconButton || $0 is MokaCore.FolioIconButton) }
        XCTAssertEqual(all.map(\.title), ["Accept", "Edit…", "Dismiss"])
        XCTAssertTrue(all.allSatisfy(\.isEnabled), "a stale review must not disable the decisions")
        all[0].performClick(nil)
        XCTAssertEqual(received, .accepted)
        all[2].performClick(nil)
        XCTAssertEqual(received, .rejected)
    }

    func testReviewAgentDefaultsToTheDefaultAgentProfile() throws {
        var s = AppSettings()
        XCTAssertNil(s.reviewAgentProfileID)
        s.reviewAgentProfileID = "codex"
        let data = try JSONEncoder().encode(s)
        let again = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertEqual(again.reviewAgentProfileID, "codex")
        XCTAssertTrue(again.effectiveAgentProfiles.contains { $0.id == "codex" })
    }

    func testDefaultReviewModelSurvivesEncodingAndIsOptional() throws {
        var s = AppSettings()
        XCTAssertNil(s.reviewModel)
        XCTAssertEqual(s.reviewAgentProfile?.id, s.defaultAgentProfileID)
        s.reviewModel = "model-a"
        let again = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(again.reviewModel, "model-a")
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"enabledPlugins": ["phpIntelligence"]}"#.utf8))
        XCTAssertNil(old.reviewModel)
    }
}

private struct FindingReviewBackend: ReviewBackend {
    let base: String
    let head: String
    let provider = ReviewProvider.github
    let request = PullRequestSummary(number: 1, title: "Check change", author: "test", sourceBranch: "feature",
                                     targetBranch: "main", state: "open", isDraft: false, url: "",
                                     reviewDecision: nil, checksStatus: nil)

    func list(state: ReviewListFilter) async throws -> [PullRequestSummary] { [request] }
    func summary(number: Int) async throws -> PullRequestSummary { throw unsupported }
    func details(number: Int) async throws -> PullRequestDetails { (request, "", [], []) }
    func revisions(number: Int) async throws -> (base: String?, head: String) { (base, head) }

    func diff(number: Int) async throws -> String { throw unsupported }
    func comment(number: Int, body: String) async throws { throw unsupported }
    func lineComment(number: Int, path: String, line: Int, body: String) async throws { throw unsupported }
    func approve(number: Int) async throws { throw unsupported }
    func merge(number: Int, method: MergeMethod) async throws { throw unsupported }
    func checkout(number: Int) async throws { throw unsupported }
    func createRequest(title: String, body: String, source: String, target: String) async throws -> String { throw unsupported }
    func status(number: Int) async throws -> PullRequestStatus { throw unsupported }
    func close(number: Int) async throws { throw unsupported }

    private var unsupported: ReviewError { .failed("Unexpected operation in finding navigation test") }
}
