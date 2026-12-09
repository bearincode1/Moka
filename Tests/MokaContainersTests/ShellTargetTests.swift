import XCTest
@testable import MokaContainers

final class ShellTargetTests: XCTestCase {
    func testParsesDockerPs() throws {
        let c = try DockerParse.containers(fixtureText("docker-ps.txt"))
        XCTAssertEqual(c.map(\.name), ["moka-mysql-1", "moka-redis-1"])
        XCTAssertEqual(c[0].image, "mysql:8")
        XCTAssertEqual(c[0].status, "Up 3 hours")
        XCTAssertEqual(c[0].id, "a1b2c3d4e5f6")
        XCTAssertEqual(try DockerParse.containers(""), [])
        XCTAssertThrowsError(try DockerParse.containers("Cannot connect"))
    }

    func testQuote() {
        XCTAssertEqual(ShellQuote.quote("gke_metro-markets-dev_europe-west1_feature-cluster-development"),
                       "gke_metro-markets-dev_europe-west1_feature-cluster-development")
        XCTAssertEqual(ShellQuote.quote("it's"), "'it'\\''s'")
        XCTAssertEqual(ShellQuote.quote("a b"), "'a b'")
        XCTAssertEqual(ShellQuote.quote(""), "''")
        XCTAssertEqual(ShellQuote.quote("$(rm -rf ~)"), "'$(rm -rf ~)'")
    }

    func testPodCommand() {
        let t = ShellTarget.pod(context: "orbstack", namespace: "my ns", pod: "api-1", container: "php-fpm")
        XCTAssertEqual(t.command, "exec kubectl --context orbstack -n 'my ns' exec -it api-1 -c php-fpm -- sh -c 'command -v bash >/dev/null && exec bash || exec sh'")
        XCTAssertEqual(t.tabTitle, "api-1")
        XCTAssertFalse(t.isProduction)
        XCTAssertTrue(ShellTarget.pod(context: "gke_x-prod_y", namespace: "n", pod: "p", container: "c").isProduction)
    }

    func testDockerCommand() {
        let t = ShellTarget.docker(container: "moka-mysql-1")
        XCTAssertEqual(t.command, "exec docker exec -it moka-mysql-1 sh -c 'command -v bash >/dev/null && exec bash || exec sh'")
        XCTAssertEqual(t.tabTitle, "moka-mysql-1")
        XCTAssertFalse(t.isProduction)
        XCTAssertEqual(ShellTarget.pod(context: "c", namespace: "n", pod: "api-7f9c5d8b4-x2kzq", container: "x").tabTitle,
                       "api-7f9c…-x2kzq")
    }
}
