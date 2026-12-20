import XCTest
import AppKit
@testable import MokaApp
import MokaCore
import MokaContainers
@testable import MokaTerminal

/// The Kubernetes & Docker plugin in the project window: its gate, the right-stripe tool, and Open Shell into the Terminal.
@MainActor
final class ContainersToolTests: XCTestCase {
    private var root = ""
    private var record: ProjectRecord!
    private var controllers: [ProjectWindowController] = []
    private var environment: AppEnvironment!
    private let runner = StubRunner()

    override func setUp() async throws {
        root = canonicalPath(NSTemporaryDirectory() + "containers-tool-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        record = ProjectRecord(name: "containers", rootPath: root)
        // Settings live in a scratch store, never the user's own settings file.
        environment = AppEnvironment(store: ProjectStore(baseURL: URL(fileURLWithPath: root + "/app-data")))
    }

    override func tearDown() async throws {
        for c in controllers {
            for key in [c.leftToolKey, c.rightToolKey] { UserDefaults.standard.removeObject(forKey: key) }
            ContainersMemory(projectID: c.project.id.uuidString).removeAll()
            c.close()
        }
        controllers = []
        try? FileManager.default.removeItem(atPath: root)
    }

    /// A project window with the plugin switched on (or off) in the app settings.
    private func controller(enabled: Bool) -> ProjectWindowController {
        environment.update { s in
            if enabled { s.enabledPlugins.insert(.containers) } else { s.enabledPlugins.remove(.containers) }
        }
        let c = ProjectWindowController(project: record, environment: environment)
        c.containersRunner = runner   // no real kubectl or docker
        controllers.append(c)
        c.containersSettingsChanged()
        return c
    }

    func testGate() {
        var s = AppSettings(), p = ProjectSettings()
        XCTAssertFalse(PluginID.defaultEnabled.contains(.containers))
        XCTAssertFalse(ProjectWindowController.containersEnabled(settings: s, projectSettings: p))
        s.enabledPlugins.insert(.containers)
        XCTAssertTrue(ProjectWindowController.containersEnabled(settings: s, projectSettings: p))
        p.disabledPlugins.insert(.containers)
        XCTAssertFalse(ProjectWindowController.containersEnabled(settings: s, projectSettings: p))
    }

    func testToolIdentity() {
        XCTAssertEqual(StatusBar.Tool.containers.rawValue, "Containers")
        XCTAssertEqual(StatusBar.Tool.containers.anchor, .right)
        XCTAssertEqual(StatusBar.Tool.containers.symbol, "shippingbox")
        XCTAssertEqual(StatusBar.Tool.containers.icon, .containers)
        XCTAssertEqual(StatusBar.Tool.containers.shortcutHint, "⌃⌥K")
        XCTAssertEqual(PluginID.containers.title, "Kubernetes & Docker")
        XCTAssertEqual(PluginID.containers.summary,
                       "Browse Kubernetes pods and Docker containers through your own kubectl and docker, and open a shell in one.")
        XCTAssertEqual(PluginID.containers.cost, "Low (runs kubectl / docker on demand)")
    }

    /// Folio II: one tool column; Containers sits right after Database in its lower group.
    func testToolColumnHasContainersAfterDatabase() {
        let c = controller(enabled: true)
        XCTAssertEqual(Array(c.leftStripe.bottomTools.prefix(2)), [.database, .containers])
        XCTAssertFalse(c.leftStripe.isToolHidden(.containers))
    }

    func testDisabledPluginHidesStripeAndRefusesTool() {
        let c = controller(enabled: false)
        XCTAssertTrue(c.leftStripe.isToolHidden(.containers))
        c.showTool(.containers)
        XCTAssertNotEqual(c.visibleTool(at: .right), .containers)
        XCTAssertNil(c.containersPanel)
        XCTAssertNil(c.makeContainersPanel())
    }

    func testDisabledForThisProjectOnly() {
        let c = controller(enabled: true)
        c.projectSettings.disabledPlugins.insert(.containers)
        c.containersSettingsChanged()
        XCTAssertTrue(c.leftStripe.isToolHidden(.containers))
        c.showTool(.containers)
        XCTAssertNotEqual(c.visibleTool(at: .right), .containers)
    }

    func testShowsAndTurningOffClosesTheOpenTool() {
        let c = controller(enabled: true)
        c.showTool(.containers)
        XCTAssertEqual(c.visibleTool(at: .right), .containers)
        XCTAssertNotNil(c.containersPanel)
        let expectation = expectation(description: "the panel loads through the injected runner")
        runner.onResolve = { expectation.fulfill() }
        wait(for: [expectation], timeout: 5)
        c.projectSettings.disabledPlugins.insert(.containers)
        c.containersSettingsChanged()
        XCTAssertNil(c.visibleTool(at: .right))
        XCTAssertNil(c.containersPanel)
    }

    /// Pod names change on every deploy: opening the tool window again lists again.
    func testReopeningTheToolLoadsAgain() {
        let c = controller(enabled: true)
        let first = expectation(description: "first load")
        first.assertForOverFulfill = false
        runner.onEveryResolve = { first.fulfill() }
        c.showTool(.containers)
        wait(for: [first], timeout: 5)
        runner.onEveryResolve = nil
        let settle = expectation(description: "the first load's last calls")
        settle.isInverted = true
        wait(for: [settle], timeout: 0.5)
        c.hideDock(.right)
        XCTAssertNil(c.visibleTool(at: .right))
        let again = expectation(description: "loads again on reopen")
        again.assertForOverFulfill = false
        runner.onEveryResolve = { again.fulfill() }
        c.showTool(.containers)
        wait(for: [again], timeout: 5)
    }

    func testOpenShellRunsInANewTerminalTab() async {
        let c = controller(enabled: true)
        await c.bootstrapTask?.value
        c.openContainerShell(.docker(container: "moka-mysql-1"), confirm: { _ in XCTFail("not production"); return false })
        XCTAssertEqual(c.visibleTool(at: .bottom), .terminal)
        XCTAssertEqual(c.terminalPanel.activeSession?.title, "moka-mysql-1")
        XCTAssertEqual(c.terminalPanel.activeSession?.isProduction, false)
        c.terminalPanel.terminateAll()
    }

    func testProductionShellNeedsConfirmation() async {
        let c = controller(enabled: true)
        await c.bootstrapTask?.value
        let before = c.terminalPanel.activeSession
        let target = ShellTarget.pod(context: "gke_x-prod_y", namespace: "n", pod: "p-1", container: "c")
        var asked: [ShellTarget] = []
        c.openContainerShell(target, confirm: { asked.append($0); return false })
        XCTAssertEqual(asked, [target])
        XCTAssertTrue(c.terminalPanel.activeSession === before, "cancel opens nothing")
        XCTAssertNotEqual(c.visibleTool(at: .bottom), .terminal, "cancel doesn't even show the Terminal")
        c.openContainerShell(target, confirm: { _ in true })
        XCTAssertEqual(c.terminalPanel.activeSession?.isProduction, true)
        XCTAssertEqual(c.terminalPanel.activeSession?.title, "PROD · p-1")
        c.terminalPanel.terminateAll()
    }
}

/// Knows no tools, so nothing runs; records that it was asked.
final class StubRunner: CommandRunner, @unchecked Sendable {
    var onResolve: (() -> Void)?
    var onEveryResolve: (() -> Void)?
    private var fired = false
    func resolve(_ tool: String) async -> String? {
        await MainActor.run { if !fired { fired = true; onResolve?() }; onEveryResolve?() }
        return nil
    }
    func run(_ executable: String, _ args: [String], timeout: TimeInterval) async throws -> ShellResult {
        throw ContainersError.toolNotFound(executable)
    }
}
