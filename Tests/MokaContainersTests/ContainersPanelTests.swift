import XCTest
import AppKit
import MokaCore
@testable import MokaContainers

@MainActor
final class ContainersPanelTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() async throws {
        suite = "ContainersPanelTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private static let emptyList = #"{"apiVersion":"v1","kind":"List","items":[]}"#

    /// Contexts c1 (current), c2 and a production one; my-feature has the fixture pods in every context.
    private func runner() throws -> FakeRunner {
        let ns = try fixtureText("namespaces.json"), pods = try fixtureText("pods.json")
        var results: [String: FakeRunner.Answer] = [
            "kubectl config get-contexts -o name": .ok("c1\nc2\ngke_x-prod_y\n"),
            "kubectl config current-context": .ok("c1\n"),
            "docker ps --format {{json .}}": .ok(try fixtureText("docker-ps.txt")),
            "docker context show": .ok("orbstack\n"),
        ]
        for c in ["c1", "c2", "gke_x-prod_y"] {
            results["kubectl --context \(c) get namespaces -o json"] = .ok(ns)
            results["kubectl --context \(c) -n my-feature get pods -o json"] = .ok(pods)
            results["kubectl --context \(c) -n default get pods -o json"] = .ok(Self.emptyList)
        }
        return FakeRunner(tools: ["kubectl", "docker"], results: results)
    }

    private func panel(_ r: FakeRunner, memory: ContainersMemory? = nil) -> ContainersPanel {
        let m = memory ?? ContainersMemory(projectID: "p1", defaults: defaults)
        return ContainersPanel(kube: KubeClient(runner: r), docker: DockerClient(runner: r), memory: m)
    }

    func testRestoresRememberedContextAndNamespace() async throws {
        let m = ContainersMemory(projectID: "p1", defaults: defaults)
        m.context = "c2"
        m.setNamespace("my-feature", for: "c2")
        let p = panel(try runner(), memory: m)
        await p.reload()
        XCTAssertEqual(p.contexts, ["c1", "c2", "gke_x-prod_y"])
        XCTAssertEqual(p.selectedContext, "c2")
        XCTAssertEqual(p.namespaces, ["default", "kube-system", "my-feature"])
        XCTAssertEqual(p.selectedNamespace, "my-feature")
        XCTAssertEqual(p.visibleGroups.map(\.name), ["api", "redis", "worker", "Other"])
        XCTAssertNil(p.kubeMessage)
    }

    func testMemoryIsPerProject() {
        let a = ContainersMemory(projectID: "p1", defaults: defaults)
        let b = ContainersMemory(projectID: "p2", defaults: defaults)
        a.context = "c2"
        a.setNamespace("ns", for: "c2")
        XCTAssertNil(b.context)
        XCTAssertNil(b.namespace(for: "c2"))
        XCTAssertEqual(ContainersMemory(projectID: "p1", defaults: defaults).namespace(for: "c2"), "ns")
    }

    func testFirstRunUsesCurrentContext() async throws {
        let r = try runner()
        let p = panel(r)
        await p.reload()
        XCTAssertEqual(p.selectedContext, "c1")
        XCTAssertNil(p.selectedNamespace)
        XCTAssertFalse(r.calls.contains { $0.contains("get pods") })
    }

    func testMissingRememberedContextFallsBack() async throws {
        let m = ContainersMemory(projectID: "p1", defaults: defaults)
        m.context = "gone"
        let p = panel(try runner(), memory: m)
        await p.reload()
        XCTAssertEqual(p.selectedContext, "c1")

        let r = try runner()
        r.set("kubectl config current-context", .fail("error: current-context is not set\n"))
        let m2 = ContainersMemory(projectID: "p2", defaults: defaults)
        m2.context = "gone"
        let p2 = panel(r, memory: m2)
        await p2.reload()
        XCTAssertEqual(p2.selectedContext, "c1")   // the first context
    }

    func testSelectingRemembers() async throws {
        let m = ContainersMemory(projectID: "p1", defaults: defaults)
        let p = panel(try runner(), memory: m)
        await p.reload()
        await p.selectContext("c2")
        await p.selectNamespace("my-feature")
        XCTAssertEqual(m.context, "c2")
        XCTAssertEqual(m.namespace(for: "c2"), "my-feature")
    }

    func testStaleLoadIsDropped() async throws {
        let r = try runner()
        r.set("kubectl --context c1 -n a get pods -o json", .ok(try fixtureText("pods.json")))
        r.set("kubectl --context c1 -n b get pods -o json", .ok(Self.emptyList))
        let delayed = DelayingRunner(base: r, delays: ["kubectl --context c1 -n a get pods -o json": 0.3])
        let p = ContainersPanel(kube: KubeClient(runner: delayed), docker: DockerClient(runner: delayed),
                                memory: ContainersMemory(projectID: "p1", defaults: defaults))
        await p.reload()
        let first = Task { await p.selectNamespace("a") }
        try await Task.sleep(nanoseconds: 50_000_000)
        await p.selectNamespace("b")
        await first.value
        XCTAssertEqual(p.selectedNamespace, "b")
        XCTAssertEqual(p.visibleGroups, [])
        XCTAssertEqual(p.kubeMessage, "No pods in b")
    }

    func testEmptyNamespaceMessage() async throws {
        let p = panel(try runner())
        await p.reload()
        await p.selectNamespace("default")
        XCTAssertEqual(p.kubeMessage, "No pods in default")
        XCTAssertEqual(p.visibleGroups, [])
    }

    func testFilterNarrowsPods() async throws {
        let p = panel(try runner())
        await p.reload()
        await p.selectNamespace("my-feature")
        p.setPodFilter("x2k")
        XCTAssertEqual(p.visibleGroups.map(\.name), ["api"])
        XCTAssertEqual(p.visibleGroups.first?.pods.map(\.name), ["api-7f9c5d8b4-x2kzq"])
        p.setPodFilter("")
        XCTAssertEqual(p.visibleGroups.count, 4)
    }

    func testForbiddenNamespacesBecomeFreeText() async throws {
        let r = try runner()
        r.set("kubectl --context c1 get namespaces -o json", .fail("Error from server (Forbidden): namespaces is forbidden\n"))
        r.set("kubectl --context c1 -n typed get pods -o json", .ok(try fixtureText("pods.json")))
        let p = panel(r)
        await p.reload()
        XCTAssertTrue(p.namespaceIsFreeText)
        XCTAssertNil(p.kubeMessage)
        await p.selectNamespace("typed")
        XCTAssertEqual(p.visibleGroups.count, 4)
    }

    func testErrorsShowInTheirSection() async throws {
        let r = try runner()
        r.set("kubectl --context c1 -n my-feature get pods -o json", .fail("ERROR: gcloud auth login required\n"))
        r.set("docker ps --format {{json .}}", .fail("Cannot connect to the Docker daemon at unix:///var/run/docker.sock.\n"))
        let p = panel(r)
        await p.reload()
        await p.selectNamespace("my-feature")
        XCTAssertEqual(p.kubeMessage, "ERROR: gcloud auth login required")
        XCTAssertEqual(p.dockerMessage, "Docker isn't running")
        XCTAssertEqual(p.dockerContainers, [])
        XCTAssertEqual(p.selectedContext, "c1")
    }

    func testMissingKubectlShowsInstallHint() async {
        let r = FakeRunner(tools: ["docker"], results: ["docker ps --format {{json .}}": .ok("")])
        let p = panel(r)
        await p.reload()
        XCTAssertEqual(p.kubeMessage, "kubectl not found. Install it with `brew install kubectl`.")
        XCTAssertEqual(p.dockerContainers, [])
        XCTAssertEqual(p.dockerMessage, "No running containers")
    }

    func testDockerListAndContext() async throws {
        let p = panel(try runner())
        await p.reload()
        XCTAssertEqual(p.dockerContainers.map(\.name), ["moka-mysql-1", "moka-redis-1"])
        XCTAssertEqual(p.dockerContextName, "orbstack")
        XCTAssertNil(p.dockerMessage)
    }

    func testProductionContextFlag() async throws {
        let p = panel(try runner())
        await p.reload()
        XCTAssertFalse(p.isProductionSelected)
        await p.selectContext("gke_x-prod_y")
        XCTAssertTrue(p.isProductionSelected)
        await p.selectContext("c1")
        XCTAssertFalse(p.isProductionSelected)
    }

    func testActivatePodOpensSingleContainer() async throws {
        let p = panel(try runner())
        var opened: [ShellTarget] = []
        p.onOpenShell = { opened.append($0) }
        await p.reload()
        await p.selectNamespace("my-feature")
        p.activatePod(named: "api-7f9c5d8b4-p8qrs")
        XCTAssertEqual(opened, [.pod(context: "c1", namespace: "my-feature", pod: "api-7f9c5d8b4-p8qrs", container: "php-fpm")])
    }

    func testActivatePodAsksForContainer() async throws {
        let p = panel(try runner())
        var opened: [ShellTarget] = []
        var offered: [String] = []
        p.onOpenShell = { opened.append($0) }
        p.choosePresenter = { names, choose in offered = names; choose("nginx") }
        await p.reload()
        await p.selectNamespace("my-feature")
        p.activatePod(named: "api-7f9c5d8b4-x2kzq")
        XCTAssertEqual(offered, ["php-fpm", "nginx"])
        XCTAssertEqual(opened, [.pod(context: "c1", namespace: "my-feature", pod: "api-7f9c5d8b4-x2kzq", container: "nginx")])
    }

    func testActivateNotRunningPodShowsNotice() async throws {
        let p = panel(try runner())
        var opened: [ShellTarget] = []
        p.onOpenShell = { opened.append($0) }
        await p.reload()
        await p.selectNamespace("my-feature")
        p.activatePod(named: "worker-5d4b6c7f8-zz1ab")
        XCTAssertEqual(opened, [])
        XCTAssertEqual(p.notice, "worker-5d4b…-zz1ab isn't running (CrashLoopBackOff)")
        XCTAssertEqual(p.visibleGroups.count, 4, "the list stays")
    }

    func testActivateDockerContainer() async throws {
        let p = panel(try runner())
        var opened: [ShellTarget] = []
        p.onOpenShell = { opened.append($0) }
        await p.reload()
        p.activateContainer(named: "moka-mysql-1")
        XCTAssertEqual(opened, [.docker(container: "moka-mysql-1")])
    }

    func testAgeText() {
        let now = Date(timeIntervalSince1970: 100_000)
        XCTAssertEqual(ageText(since: now.addingTimeInterval(-30), now: now), "30s")
        XCTAssertEqual(ageText(since: now.addingTimeInterval(-12 * 60), now: now), "12m")
        XCTAssertEqual(ageText(since: now.addingTimeInterval(-3 * 3600), now: now), "3h")
        XCTAssertEqual(ageText(since: now.addingTimeInterval(-2 * 86400), now: now), "2d")
        XCTAssertEqual(ageText(since: nil, now: now), "")
    }

    /// Seen in the app: the pod column stayed at its default width, so pod names collapsed to nothing
    /// and group names were cut short in a 320-pt-wide panel.
    /// Folio II: Fraunces section titles in sentence case, pod and container names in IBM Plex Mono.
    func testFolioLookAndSnapshots() async throws {
        RoastTestTheme.registerRepoFonts()
        for dark in [true, false] {
            let m = ContainersMemory(projectID: "p1", defaults: defaults)
            m.context = "c1"
            m.setNamespace("my-feature", for: "c1")
            let p = panel(try runner(), memory: m)
            var titles: [NSTextField] = []
            p.frame = NSRect(x: 0, y: 0, width: 380, height: 560)
            await p.reload()
            RoastTestTheme.with(dark: dark, roast: true) {
                let host = ThemedView(frame: p.frame)
                host.fill = { $0.panel }
                p.autoresizingMask = [.width, .height]
                host.addSubview(p)
                host.layoutSubtreeIfNeeded()
                titles = Self.all(NSTextField.self, in: p).filter { $0.font?.fontName == FolioTool.sectionTitleFont().fontName }
                ViewSnapshot.write(host, size: host.frame.size, dark: dark, name: "screen-containers-\(dark ? "dark" : "light")-roast")
            }
            XCTAssertEqual(Set(titles.map(\.stringValue)), ["Kubernetes", "Docker · orbstack"])
        }
    }
    private static func all<T: NSView>(_ type: T.Type, in v: NSView) -> [T] {
        ((v as? T).map { [$0] } ?? []) + v.subviews.flatMap { all(type, in: $0) }
    }

    func testPodNamesGetTheFullWidth() async throws {
        let m = ContainersMemory(projectID: "p1", defaults: defaults)
        m.context = "c1"
        m.setNamespace("my-feature", for: "c1")
        let p = panel(try runner(), memory: m)
        p.frame = NSRect(x: 0, y: 0, width: 320, height: 600)
        await p.reload()
        p.layoutSubtreeIfNeeded()

        let outline = try XCTUnwrap(Self.find(NSOutlineView.self, in: p))
        let visible = try XCTUnwrap(outline.enclosingScrollView).contentView.bounds.width
        XCTAssertGreaterThan(visible, 250)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(outline.outlineTableColumn).width, visible - 40)   // source-list insets

        let podRow = try XCTUnwrap((0..<outline.numberOfRows).first { outline.level(forRow: $0) == 1 })
        let cell = try XCTUnwrap(outline.view(atColumn: 0, row: podRow, makeIfNecessary: true) as? NSTableCellView)
        cell.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(try XCTUnwrap(cell.textField).frame.width, 60, "pod name has no room")
    }

    /// Pod names change on every deploy: reopening the tool window lists the namespace's pods again, keeping the
    /// context and namespace, and Docker too.
    func testRefreshOnShowReloadsPodsAndDocker() async throws {
        let m = ContainersMemory(projectID: "p1", defaults: defaults)
        m.context = "c1"
        m.setNamespace("my-feature", for: "c1")
        let r = try runner()
        let p = panel(r, memory: m)
        await p.reload()
        XCTAssertFalse(p.visibleGroups.isEmpty)
        r.set("kubectl --context c1 -n my-feature get pods -o json", .ok(Self.emptyList))
        r.set("docker ps --format {{json .}}", .ok(""))
        await p.refreshOnShow()
        XCTAssertEqual(p.selectedContext, "c1")
        XCTAssertEqual(p.selectedNamespace, "my-feature")
        XCTAssertEqual(p.kubeMessage, "No pods in my-feature")
        XCTAssertEqual(p.dockerContainers, [])
        XCTAssertEqual(r.calls.filter { $0 == "kubectl config get-contexts -o name" }.count, 1, "no full reload")
    }

    /// A listing that failed (expired GKE login) is tried again from the start when the window reopens.
    func testRefreshOnShowRetriesAFailedLoad() async throws {
        let r = try runner()
        r.set("kubectl config get-contexts -o name", .fail("ERROR: gcloud auth login required\n"))
        let p = panel(r)
        await p.reload()
        XCTAssertEqual(p.kubeMessage, "ERROR: gcloud auth login required")
        r.set("kubectl config get-contexts -o name", .ok("c1\n"))
        await p.refreshOnShow()
        XCTAssertEqual(p.contexts, ["c1"])
        XCTAssertEqual(p.selectedContext, "c1")
    }

    /// Seen in the app: with a production context selected the popup went blank, hiding the red "● name".
    func testProductionContextShowsInThePopup() async throws {
        let p = panel(try runner())
        await p.reload()
        await p.selectContext("gke_x-prod_y")
        let popup = try XCTUnwrap(Self.find(NSPopUpButton.self, in: p))
        XCTAssertEqual(popup.indexOfSelectedItem, 2)
        XCTAssertEqual(popup.selectedItem?.attributedTitle?.string, "● gke_x-prod_y")
        await p.selectContext("c2")
        XCTAssertEqual(popup.indexOfSelectedItem, 1)
    }

    private static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let v = view as? T { return v }
        for s in view.subviews { if let v = find(type, in: s) { return v } }
        return nil
    }
}

/// Wraps a runner and delays some calls.
final class DelayingRunner: CommandRunner, @unchecked Sendable {
    let base: CommandRunner
    let delays: [String: TimeInterval]
    init(base: CommandRunner, delays: [String: TimeInterval]) { self.base = base; self.delays = delays }
    func resolve(_ tool: String) async -> String? { await base.resolve(tool) }
    func run(_ executable: String, _ args: [String], timeout: TimeInterval) async throws -> ShellResult {
        let key = ([(executable as NSString).lastPathComponent] + args).joined(separator: " ")
        if let d = delays[key] { try await Task.sleep(nanoseconds: UInt64(d * 1_000_000_000)) }
        return try await base.run(executable, args, timeout: timeout)
    }
}
