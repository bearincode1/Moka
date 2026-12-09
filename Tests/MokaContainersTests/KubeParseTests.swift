import XCTest
@testable import MokaContainers

func fixture(_ name: String) throws -> Data {
    let url = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/" + name, withExtension: nil))
    return try Data(contentsOf: url)
}

func fixtureText(_ name: String) throws -> String { String(decoding: try fixture(name), as: UTF8.self) }

final class KubeParseTests: XCTestCase {
    private func pod(_ name: String) throws -> KubePod {
        try XCTUnwrap(try KubeParse.pods(fixture("pods.json")).first { $0.name == name })
    }

    func testParsesPods() throws {
        let pods = try KubeParse.pods(fixture("pods.json"))
        XCTAssertEqual(pods.count, 5)
        let api = try pod("api-7f9c5d8b4-x2kzq")
        XCTAssertEqual(api.namespace, "my-feature")
        XCTAssertEqual(api.containers, ["php-fpm", "nginx"])   // no init container
        XCTAssertEqual(api.defaultContainer, "php-fpm")
        XCTAssertEqual(api.readyText, "2/2")
        XCTAssertEqual(api.statusText, "Running")
        XCTAssertEqual(api.ownerKind, "ReplicaSet")
        XCTAssertNotNil(api.startTime)
        XCTAssertTrue(api.isRunning)
    }

    func testWaitingReasonWinsOverPhase() throws {
        XCTAssertEqual(try pod("worker-5d4b6c7f8-zz1ab").statusText, "CrashLoopBackOff")
        XCTAssertEqual(try pod("worker-5d4b6c7f8-zz1ab").readyText, "0/1")
        XCTAssertEqual(try pod("debug-shell").statusText, "ContainerCreating")
    }

    func testTerminatingPodIsNotRunning() throws {
        let p = try pod("redis-0")
        XCTAssertTrue(p.terminating)
        XCTAssertEqual(p.statusText, "Terminating")
        XCTAssertFalse(p.isRunning)
        XCTAssertEqual(p.shellChoice(), .notRunning("redis-0 isn't running (Terminating)"))
    }

    func testGroupsByOwner() throws {
        let groups = KubeParse.group(try KubeParse.pods(fixture("pods.json")))
        XCTAssertEqual(groups.map(\.name), ["api", "redis", "worker", "Other"])
        XCTAssertEqual(groups[0].pods.map(\.name), ["api-7f9c5d8b4-p8qrs", "api-7f9c5d8b4-x2kzq"])
        XCTAssertEqual(groups[3].pods.map(\.name), ["debug-shell"])
    }

    func testShellChoice() throws {
        XCTAssertEqual(try pod("api-7f9c5d8b4-p8qrs").shellChoice(), .open("php-fpm"))
        XCTAssertEqual(try pod("api-7f9c5d8b4-x2kzq").shellChoice(), .choose(["php-fpm", "nginx"]))   // default first
        XCTAssertEqual(try pod("worker-5d4b6c7f8-zz1ab").shellChoice(),
                       .notRunning("worker-5d4b…-zz1ab isn't running (CrashLoopBackOff)"))
        XCTAssertEqual(try pod("debug-shell").shellChoice(), .notRunning("debug-shell isn't running (ContainerCreating)"))
    }

    func testParsesNamespacesAndContexts() throws {
        XCTAssertEqual(try KubeParse.namespaces(fixture("namespaces.json")), ["default", "kube-system", "my-feature"])
        XCTAssertEqual(KubeParse.contexts("orbstack\n gke_x-prod_y \n\n"), ["orbstack", "gke_x-prod_y"])
    }

    func testBadJSONThrows() {
        XCTAssertThrowsError(try KubeParse.pods(Data("not json".utf8)))
    }

    func testProductionRule() {
        XCTAssertTrue(isProductionContext("gke_metro-markets-prod_europe-west1_cluster-production"))
        XCTAssertTrue(isProductionContext("PROD-eu"))
        XCTAssertFalse(isProductionContext("gke_metro-markets-staging_europe-west1_cluster-staging"))
        XCTAssertFalse(isProductionContext("orbstack"))
    }

    func testShortTitle() {
        XCTAssertEqual(shortTitle("api-7f9c5d8b4-x2kzq"), "api-7f9c…-x2kzq")
        XCTAssertEqual(shortTitle("worker-5d4b6c7f8-zz1ab"), "worker-5d4b…-zz1ab")
        XCTAssertEqual(shortTitle("moka-mysql-1"), "moka-mysql-1")
        XCTAssertEqual(shortTitle("redis-0"), "redis-0")
        XCTAssertLessThanOrEqual(shortTitle(String(repeating: "a", count: 60)).count, 30)
    }
}
