import XCTest
import MokaCore
@testable import MokaContainers

final class ClientTests: XCTestCase {
    func testPodsCallPassesContextAndNamespace() async throws {
        let r = FakeRunner(tools: ["kubectl"], results: ["kubectl --context c1 -n ns get pods -o json": .ok(try fixtureText("pods.json"))])
        let pods = try await KubeClient(runner: r).pods(context: "c1", namespace: "ns")
        XCTAssertEqual(pods.count, 5)
        XCTAssertEqual(r.calls, ["kubectl --context c1 -n ns get pods -o json"])
        XCTAssertFalse(r.calls.contains { $0.contains("use-context") || $0.contains("set-context") })
    }

    func testContextsAndCurrentContext() async throws {
        let r = FakeRunner(tools: ["kubectl"], results: [
            "kubectl config get-contexts -o name": .ok("orbstack\ngke_x-prod_y\n"),
            "kubectl config current-context": .ok("orbstack\n"),
        ])
        let k = KubeClient(runner: r)
        let contexts = try await k.contexts()
        XCTAssertEqual(contexts, ["orbstack", "gke_x-prod_y"])
        let current = await k.currentContext()
        XCTAssertEqual(current, "orbstack")
        let none = await KubeClient(runner: FakeRunner(tools: ["kubectl"])).currentContext()
        XCTAssertNil(none)
    }

    func testNamespaces() async throws {
        let r = FakeRunner(tools: ["kubectl"], results: ["kubectl --context c1 get namespaces -o json": .ok(try fixtureText("namespaces.json"))])
        let ns = try await KubeClient(runner: r).namespaces(context: "c1")
        XCTAssertEqual(ns, ["default", "kube-system", "my-feature"])
    }

    func testMissingKubectl() async {
        await XCTAssertThrowsErrorAsync(try await KubeClient(runner: FakeRunner(tools: [])).contexts()) {
            XCTAssertEqual($0 as? ContainersError, .toolNotFound("kubectl"))
        }
        XCTAssertEqual(ContainersError.toolNotFound("kubectl").message, "kubectl not found. Install it with `brew install kubectl`.")
        XCTAssertEqual(ContainersError.toolNotFound("docker").message,
                       "docker not found. Install it with `brew install --cask docker` or OrbStack.")
    }

    func testZeroExitWithStderrIsSuccess() async throws {
        let r = FakeRunner(tools: ["kubectl"], results: ["kubectl config get-contexts -o name":
            .result(ShellResult(exitCode: 0, stdout: "orbstack\n", stderr: "W1208 gke-gcloud-auth-plugin notice\n"))])
        let contexts = try await KubeClient(runner: r).contexts()
        XCTAssertEqual(contexts, ["orbstack"])
    }

    func testForbiddenNamespaces() async {
        let r = FakeRunner(tools: ["kubectl"], results: ["kubectl --context c1 get namespaces -o json":
            .fail("Error from server (Forbidden): namespaces is forbidden: User \"x\" cannot list\n")])
        await XCTAssertThrowsErrorAsync(try await KubeClient(runner: r).namespaces(context: "c1")) {
            guard case .forbidden = $0 as? ContainersError else { return XCTFail("\($0)") }
        }
    }

    func testFailureShowsFirstStderrLine() async {
        let r = FakeRunner(tools: ["kubectl"], results: ["kubectl --context c1 -n ns get pods -o json":
            .fail("\nERROR: gcloud auth login required\nmore\n")])
        await XCTAssertThrowsErrorAsync(try await KubeClient(runner: r).pods(context: "c1", namespace: "ns")) {
            XCTAssertEqual($0 as? ContainersError, .failed("ERROR: gcloud auth login required"))
            XCTAssertEqual(($0 as? ContainersError)?.message, "ERROR: gcloud auth login required")
        }
    }

    func testDockerContainersAndContext() async throws {
        let r = FakeRunner(tools: ["docker"], results: [
            "docker ps --format {{json .}}": .ok(try fixtureText("docker-ps.txt")),
            "docker context show": .ok("orbstack\n"),
        ])
        let d = DockerClient(runner: r)
        let containers = try await d.containers()
        XCTAssertEqual(containers.map(\.name), ["moka-mysql-1", "moka-redis-1"])
        let name = await d.contextName()
        XCTAssertEqual(name, "orbstack")
    }

    func testDockerNotRunning() async {
        let r = FakeRunner(tools: ["docker"], results: ["docker ps --format {{json .}}":
            .fail("Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?\n")])
        await XCTAssertThrowsErrorAsync(try await DockerClient(runner: r).containers()) {
            XCTAssertEqual($0 as? ContainersError, .dockerNotRunning)
        }
        XCTAssertEqual(ContainersError.dockerNotRunning.message, "Docker isn't running")
    }

    /// OrbStack stopped: docker's real wording.
    func testDockerNotRunningOrbStackWording() async {
        let r = FakeRunner(tools: ["docker"], results: ["docker ps --format {{json .}}":
            .fail("failed to connect to the docker API at unix:///Users/me/.orbstack/run/docker.sock; check if the path is correct and if the daemon is running: dial unix /Users/me/.orbstack/run/docker.sock: connect: no such file or directory\n")])
        await XCTAssertThrowsErrorAsync(try await DockerClient(runner: r).containers()) {
            XCTAssertEqual($0 as? ContainersError, .dockerNotRunning)
        }
    }

    /// A cluster that is down: kubectl prints klog lines (E1208 …) before the line that says what happened.
    func testKlogLinesAreSkipped() async {
        let stderr = """
        E1208 13:10:15.578579   38442 memcache.go:381] "Couldn't get current server API group list" err="Get \\"https://127.0.0.1:26443/api?timeout=32s\\": dial tcp 127.0.0.1:26443: connect: connection refused"
        E1208 13:10:15.579016   38442 memcache.go:381] "Couldn't get current server API group list"
        The connection to the server 127.0.0.1:26443 was refused - did you specify the right host or port?

        """
        let r = FakeRunner(tools: ["kubectl"], results: ["kubectl --context orbstack get namespaces -o json": .fail(stderr)])
        await XCTAssertThrowsErrorAsync(try await KubeClient(runner: r).namespaces(context: "orbstack")) {
            XCTAssertEqual($0 as? ContainersError,
                           .failed("The connection to the server 127.0.0.1:26443 was refused - did you specify the right host or port?"))
        }
        // Only klog lines: the first one is still better than nothing.
        let onlyKlog = FakeRunner(tools: ["kubectl"], results: ["kubectl --context c get namespaces -o json": .fail("E1208 13:10:15.5 1 x.go:1] boom\n")])
        await XCTAssertThrowsErrorAsync(try await KubeClient(runner: onlyKlog).namespaces(context: "c")) {
            XCTAssertEqual($0 as? ContainersError, .failed("E1208 13:10:15.5 1 x.go:1] boom"))
        }
    }

    func testProcessRunnerTimesOut() async {
        let start = Date()
        await XCTAssertThrowsErrorAsync(try await ProcessRunner.shared.run("/bin/sleep", ["5"], timeout: 0.3)) {
            XCTAssertEqual($0 as? ContainersError, .timedOut)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    /// The child exits but leaves a background job holding its pipes (a `.zshrc` that runs `(job &)`): the run must
    /// still end by its deadline, or the login-environment capture never returns and every listing waits on it.
    func testProcessRunnerEndsWhenABackgroundJobHoldsThePipes() async {
        let done = expectation(description: "returned")
        let start = Date()
        let outcome = OutcomeBox()
        Task {
            do { _ = try await ProcessRunner.launch("/bin/sh", ["-c", "sleep 6 & echo hi"],
                                                    environment: ProcessInfo.processInfo.environment, timeout: 0.5) }
            catch { outcome.error = error }
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 4)
        XCTAssertLessThan(Date().timeIntervalSince(start), 4)
        XCTAssertEqual(outcome.error as? ContainersError, .timedOut)
    }

    func testProcessRunnerRunsAndResolves() async throws {
        let r = try await ProcessRunner.shared.run("/bin/echo", ["hi"], timeout: 5)
        XCTAssertEqual(r.stdout, "hi\n")
        XCTAssertEqual(r.exitCode, 0)
        let sh = await ProcessRunner.shared.resolve("sh")
        XCTAssertNotNil(sh)
        let missing = await ProcessRunner.shared.resolve("definitely-not-a-tool-xyz")
        XCTAssertNil(missing)
    }

    /// The shell of Moka's terminal is the one whose tools the user installs.
    func testReadsTheEnvironmentOfTheShellGiven() async throws {
        let shell = FileManager.default.temporaryDirectory.appendingPathComponent("moka-shell-\(UUID())").path
        defer { try? FileManager.default.removeItem(atPath: shell) }
        try "#!/bin/sh\necho hello\nPATH=\"$PATH:/from/its/profile\" exec /bin/sh -c \"$2\"\n".write(toFile: shell, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell)
        let env = await LoginEnvironment.capture(shell: shell)
        XCTAssertTrue(env["PATH"]?.hasSuffix(":/from/its/profile") == true, env["PATH"] ?? "")
    }

    func testLoginEnvironmentHasPath() async {
        let env = await LoginEnvironment.current()
        XCTAssertNotNil(env["PATH"])
    }
}

private final class OutcomeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _error: Error?
    var error: Error? { get { lock.withLock { _error } } set { lock.withLock { _error = newValue } } }
}
