import XCTest
@testable import MokaWorkflows

final class TemplateRendererTests: XCTestCase {
    func testReferencesAreParsed() {
        XCTAssertEqual(TemplateRenderer.references(in: "{{task}} {{ previous.output }} {{a.output}} {{a.verdict}} {{artifacts.req}} {{run.dir}} {{loop.iteration}} {{steps.b.output}}"),
                       [.input("task"), .previousOutput, .output("a"), .verdict("a"), .artifact("req"), .run("dir"), .loop("iteration"), .output("b")])
    }

    func testOutputsAreWrappedAndArtifactsBare() throws {
        var ctx = TemplateContext(inputs: ["task": "T"], outputs: ["rev": "fix x"], verdicts: ["rev": .changesRequested],
                                  artifacts: ["req": ".moka/specs/s/requirements.md"], run: ["dir": ".moka/specs/s"],
                                  loop: (2, 3), previousID: "rev")
        XCTAssertEqual(try TemplateRenderer.render("{{task}}|{{artifacts.req}}|{{rev.verdict}}|{{loop.iteration}}/{{loop.max}}", ctx),
                       "T|.moka/specs/s/requirements.md|changesRequested|2/3")
        XCTAssertEqual(try TemplateRenderer.render("{{previous.output}}", ctx), "<<<output of rev\nfix x\n>>>")
        ctx.outputs = [:]
        XCTAssertEqual(try TemplateRenderer.render("[{{rev.output}}]", ctx), "[]")
    }

    func testUnknownNamesThrow() {
        let ctx = TemplateContext(inputs: [:], outputs: [:], verdicts: [:], artifacts: [:], run: [:], loop: nil, previousID: nil)
        XCTAssertThrowsError(try TemplateRenderer.render("{{nope}}", ctx)) { XCTAssertEqual($0 as? TemplateError, .unknown("nope")) }
        XCTAssertThrowsError(try TemplateRenderer.render("{{loop.iteration}}", ctx))
    }

    func testLongOutputIsTruncated() throws {
        let big = String(repeating: "x", count: 60_000)
        let ctx = TemplateContext(inputs: [:], outputs: ["a": big], verdicts: [:], artifacts: [:], run: [:], loop: nil, previousID: nil)
        let out = try TemplateRenderer.render("{{a.output}}", ctx)
        XCTAssertTrue(out.contains("…[truncated 10000 characters]"))
        XCTAssertLessThan(out.count, 50_100)
    }
}
