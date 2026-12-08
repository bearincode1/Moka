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

    func testProcessRunnerTimesOut() async {
        let start = Date()
        await XCTAssertThrowsErrorAsync(try await ProcessRunner.shared.run("/bin/sleep", ["5"], timeout: 0.3)) {
            XCTAssertEqual($0 as? ContainersError, .timedOut)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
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

    func testLoginEnvironmentHasPath() async {
        let env = await LoginEnvironment.current()
        XCTAssertNotNil(env["PATH"])
    }
}
