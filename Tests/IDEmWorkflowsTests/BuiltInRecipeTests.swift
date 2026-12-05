import XCTest
import IDEmAgents
import IDEmCodeReview
@testable import IDEmWorkflows

@MainActor
final class BuiltInRecipeTests: XCTestCase {
    private static let names = ["bugfix", "feature-pipeline", "goal", "investigate", "quick-fix"]

    // MARK: - Files

    func testBuiltInRecipesValidate() throws {
        XCTAssertEqual(try BuiltInResources.recipes().map(\.name), Self.names)
        for name in Self.names {
            let r = try builtInRecipe(name)
            XCTAssertEqual(r.name, name, "the name matches the file")
            XCTAssertFalse((r.description ?? "").isEmpty, name)
            for node in r.allNodes {
                guard let role = LaunchPlanner.roleID(node) else { continue }
                XCTAssertNotNil(builtInRole(role), "\(name): \(node.id) uses role \(role)")
            }
            XCTAssertEqual(RecipeValidator.validate(r, role: builtInRole), [], name)
        }
    }

    /// A repeat that stops on a step's verdict only stops if that step is told to end with the verdict line.
    func testLoopVerdictSourcesAreToldToEndWithTheirVerdict() throws {
        for name in Self.names {
            let r = try builtInRecipe(name)
            for case .loop(let loop) in r.allNodes {
                guard case .verdict(let verdict, let of)? = loop.stopCondition else { continue }
                let source = try XCTUnwrap(r.allNodes.first { $0.id == of ?? loop.steps.last?.id }, "\(name): \(loop.id)")
                guard case .step(let s) = source else { continue } // review nodes get their verdict from the engine
                let line = "VERDICT: \(verdict == .approved ? "APPROVED" : "PASSED")"
                let instructions = try XCTUnwrap(builtInRole(s.role)).instructions
                XCTAssertTrue(instructions.contains(line) || s.prompt.contains(line), "\(name): \(s.id) is not told to end with \(line)")
            }
        }
    }

    func testFeaturePipelineShape() throws {
        let r = try builtInRecipe("feature-pipeline")
        XCTAssertEqual(r.steps.map(\.id), ["requirements", "design-loop", "approve-spec", "plan", "code-loop", "validate-gate"])
        XCTAssertEqual(r.inputs["task"]?.kind, .prompt)
        XCTAssertEqual(r.inputs["task"]?.required, true)

        guard case .step(let requirements) = r.steps[0] else { return XCTFail("requirements is not a step") }
        XCTAssertEqual(requirements.role, "spec-writer")
        XCTAssertTrue(requirements.allowQuestions)
        XCTAssertEqual(requirements.artifacts, ["requirements": "{{run.dir}}/requirements.md"])

        guard case .loop(let design) = r.steps[1] else { return XCTFail("design-loop is not a repeat") }
        XCTAssertEqual(design.steps.map(\.id), ["design-draft", "design-review"])
        XCTAssertEqual(design.maxIterations, 2)
        XCTAssertEqual(design.onMaxIterations, .pause)
        guard case .verdict(.approved, of: "design-review")? = design.stopCondition else { return XCTFail("design-loop stop") }

        guard case .approval(let gate) = r.steps[2] else { return XCTFail("approve-spec is not an approval") }
        XCTAssertEqual(gate.artifacts, ["requirements", "design"])
        XCTAssertEqual(gate.reviseStep, "design-draft")

        guard case .loop(let code) = r.steps[4] else { return XCTFail("code-loop is not a repeat") }
        XCTAssertEqual(code.steps.map(\.id), ["implement", "reviews", "code-aggregate"])
        XCTAssertEqual(code.maxIterations, 3)
        guard case .verdict(.approved, of: "code-aggregate")? = code.stopCondition else { return XCTFail("code-loop stop") }
        guard case .step(let implement) = code.steps[0] else { return XCTFail("implement is not a step") }
        XCTAssertTrue(implement.continueSession)
        guard case .parallel(let reviews) = code.steps[1] else { return XCTFail("reviews is not a parallel") }
        XCTAssertEqual(reviews.joinPolicy, .allSettled)
        XCTAssertEqual(reviews.branches.map(\.id), ["review-correctness", "review-tests"])
        guard case .review(let correctness) = reviews.branches[0] else { return XCTFail("review-correctness is not a review") }
        XCTAssertEqual(correctness.role, "reviewer")

        guard case .loop(let gateLoop) = r.steps[5] else { return XCTFail("validate-gate is not a repeat") }
        XCTAssertEqual(gateLoop.steps.map(\.id), ["validate"])
        guard case .verdict(.passed, of: "validate")? = gateLoop.stopCondition else { return XCTFail("validate-gate stop") }
    }

    // MARK: - Scripted runs

    func testFeaturePipelineHappyPath() async throws {
        let (runner, host, _, reviewer, _, _) = makeRunner()
        reviewer.results = [.success([finding(.high, "Crash on empty cart")]), .success([])]
        let r = try builtInRecipe("feature-pipeline")
        let id = try await runner.launch(request(r, inputs: ["task": "Add coupons"]))
        await settle()

        let requirements = try start(host, "requirements")
        XCTAssertTrue(requirements.readOnly)
        XCTAssertTrue(requirements.prompt.contains("Add coupons"))
        XCTAssertTrue(requirements.prompt.contains("## Questions"), "the spec writer may ask questions")
        try await finish(host, "requirements", "# Requirements\nAC-1 a coupon lowers the total")

        try writeArtifact(runner, id, "design.md", "# Design")
        try await finish(host, "design-draft", "wrote design.md")
        try await finish(host, "design-review", "Sound.\nVERDICT: APPROVED")
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))

        XCTAssertTrue(runner.approve(id, key: "approve-spec"))
        XCTAssertEqual(runner.run(id)?.approvals.map(\.artifact), ["requirements", "design"])
        await settle()
        XCTAssertTrue(try start(host, "plan").readOnly)
        try await finish(host, "plan", "# Tasks\n1. Coupon model (AC-1)")

        // Pass 1: the correctness review finds a blocker, the aggregate asks for changes.
        let implement = try start(host, "implement")
        XCTAssertFalse(implement.readOnly)
        try await finish(host, "implement", "implemented")
        try await finish(host, "review-tests", "AC-1 covered.\nVERDICT: APPROVED")
        let aggregate1 = try start(host, "code-aggregate")
        XCTAssertTrue(aggregate1.prompt.contains("<<<output of review-correctness"), aggregate1.prompt)
        XCTAssertTrue(aggregate1.prompt.contains("Crash on empty cart"))
        try await finish(host, "code-aggregate", "Fix the crash.\nVERDICT: CHANGES_REQUESTED")

        // Pass 2: the coder's session continues with the findings; the aggregate approves.
        XCTAssertEqual(host.sends.map(\.id), [implement.id])
        XCTAssertTrue(host.sends[0].prompt.contains("<<<output of code-aggregate\nFix the crash."))
        host.complete(implement.id, "fixed the crash"); await settle()
        try await finish(host, "review-tests", "VERDICT: APPROVED")
        try await finish(host, "code-aggregate", "Nothing left.\nVERDICT: APPROVED")

        try await finish(host, "validate", "All tests pass. AC-1: pass\nVERDICT: PASSED")

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(host.starts.map(\.title).map { $0.replacingOccurrences(of: "My run · ", with: "") }, [
            "requirements", "design-draft", "design-review", "plan", "implement", "review-tests", "code-aggregate",
            "review-tests", "code-aggregate", "validate",
        ])
        XCTAssertEqual(run.executions["design-loop[1]/design-review"]?.verdict, .approved)
        XCTAssertEqual(run.executions["code-loop[1]/reviews/review-correctness"]?.verdict, .changesRequested)
        XCTAssertEqual(run.executions["code-loop[1]/code-aggregate"]?.verdict, .changesRequested)
        XCTAssertEqual(run.executions["code-loop[2]/reviews/review-correctness"]?.verdict, .approved)
        XCTAssertEqual(run.executions["code-loop[2]/code-aggregate"]?.verdict, .approved)
        XCTAssertEqual(run.executions["code-loop"]?.pass, 2)
        XCTAssertEqual(run.executions["validate-gate[1]/validate"]?.verdict, .passed)
        XCTAssertEqual(reviewer.calls.count, 2)
        XCTAssertEqual(try artifact(runner, id, "requirements.md"), "# Requirements\nAC-1 a coupon lowers the total")
        XCTAssertEqual(try artifact(runner, id, "tasks.md"), "# Tasks\n1. Coupon model (AC-1)")
    }

    func testQuickFixMirrorsFlows() async throws {
        let (runner, host, _, reviewer, _, _) = makeRunner()
        let id = try await runner.launch(request(try builtInRecipe("quick-fix"), inputs: ["task": "Trim the search query"]))
        await settle()

        let plan = try start(host, "plan")
        XCTAssertTrue(plan.readOnly)
        for heading in ["## Goal", "## Approach", "## Changes", "## Tests", "## Open questions", "## Questions"] {
            XCTAssertTrue(plan.prompt.contains(heading), heading)
        }
        XCTAssertTrue(plan.prompt.contains("Trim the search query"))
        let spec = "## Goal\nTrim it.\n## Approach\nIn the query builder.\n## Changes\nSearch.swift\n## Tests\nOne."
        try await finish(host, "plan", spec)
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
        XCTAssertTrue(runner.approve(id, key: "approve-spec"))
        XCTAssertEqual(runner.run(id)?.approvals.map(\.artifact), ["spec"])
        await settle()

        let implement = try start(host, "implement")
        XCTAssertFalse(implement.readOnly)
        XCTAssertTrue(implement.prompt.contains(".idem/specs/my-run/spec.md"))
        try await finish(host, "implement", "trimmed")

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(reviewer.calls.count, 1)
        XCTAssertEqual(run.executions["code-loop[1]/review"]?.verdict, .approved)
        XCTAssertEqual(run.executions["code-loop"]?.pass, 1)
        XCTAssertEqual(host.starts.map(\.title), ["My run · plan", "My run · implement"])
        XCTAssertEqual(try artifact(runner, id, "spec.md"), spec)
    }

    func testBugfixReproducesThenFixesUntilApproved() async throws {
        let (runner, host, _, reviewer, _, _) = makeRunner()
        reviewer.results = [.success([finding(.medium, "Off by one")]), .success([])]
        let id = try await runner.launch(request(try builtInRecipe("bugfix"), inputs: ["bug": "Totals are off by a cent"]))
        await settle()

        let analyze = try start(host, "analyze")
        XCTAssertTrue(analyze.readOnly)
        for section in ["Current behavior", "Expected behavior", "Unchanged behavior", "Root cause", "## Questions"] {
            XCTAssertTrue(analyze.prompt.contains(section), section)
        }
        try await finish(host, "analyze", "## Current behavior\n…\n## Root cause\nRounding.")
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
        XCTAssertTrue(runner.approve(id, key: "approve-bugfix"))
        XCTAssertEqual(runner.run(id)?.approvals.map(\.artifact), ["bugfix"])
        await settle()

        let fix = try start(host, "fix")
        XCTAssertTrue(fix.prompt.contains("failing test"), fix.prompt)
        try await finish(host, "fix", "added a failing test, then fixed the rounding")
        XCTAssertEqual(runner.run(id)?.executions["fix-loop[1]/fix-review"]?.verdict, .changesRequested)
        XCTAssertEqual(host.sends.map(\.id), [fix.id], "the coder's session continues")
        XCTAssertTrue(host.sends[0].prompt.contains("Off by one"))
        host.complete(fix.id, "fixed the off-by-one"); await settle()
        XCTAssertEqual(runner.run(id)?.executions["fix-loop[2]/fix-review"]?.verdict, .approved)

        try await finish(host, "verify", "Tests pass.\nVERDICT: PASSED")
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(run.executions["verify"]?.verdict, .passed)
        XCTAssertEqual(host.starts.map(\.title), ["My run · analyze", "My run · fix", "My run · verify"])
    }

    func testGoalLoopsUntilTheCheckPasses() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(try builtInRecipe("goal"), inputs: ["goal": "Every endpoint has a test"]))
        await settle()

        let work = try start(host, "work")
        XCTAssertTrue(work.prompt.contains("Every endpoint has a test"))
        try await finish(host, "work", "tested /users")
        try await finish(host, "check", "Missing: /orders\nVERDICT: FAILED")
        XCTAssertEqual(host.sends.map(\.id), [work.id], "the worker's session continues")
        XCTAssertTrue(host.sends[0].prompt.contains("Missing: /orders"))
        host.complete(work.id, "tested /orders"); await settle()
        try await finish(host, "check", "All covered.\nVERDICT: PASSED")

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(run.executions["work-loop[1]/check"]?.verdict, .failed)
        XCTAssertEqual(run.executions["work-loop[2]/check"]?.verdict, .passed)
        XCTAssertEqual(run.executions["work-loop"]?.pass, 2)
    }

    // MARK: - Helpers

    /// The latest session started for step `id`.
    private func start(_ host: FakeSessionHost, _ id: String) throws -> FakeSessionHost.Start {
        try XCTUnwrap(host.starts.last { $0.title == "My run · \(id)" }, "\(id) has not started")
    }

    /// Ends the turn of the latest session started for step `id`.
    private func finish(_ host: FakeSessionHost, _ id: String, _ reply: String) async throws {
        host.complete(try start(host, id).id, reply)
        await settle()
    }

    private func path(_ runner: WorkflowRunner, _ id: UUID, _ file: String) throws -> String {
        try XCTUnwrap(runner.run(id)?.worktree) + "/.idem/specs/my-run/" + file
    }

    private func writeArtifact(_ runner: WorkflowRunner, _ id: UUID, _ file: String, _ text: String) throws {
        let p = try path(runner, id, file)
        try FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try text.write(toFile: p, atomically: true, encoding: .utf8)
    }

    private func artifact(_ runner: WorkflowRunner, _ id: UUID, _ file: String) throws -> String {
        try String(contentsOfFile: try path(runner, id, file), encoding: .utf8)
    }

    private func finding(_ severity: FindingSeverity, _ title: String) -> ReviewFinding {
        ReviewFinding(id: "a.swift:1", file: "a.swift", line: 1, title: title, comment: "\(title) comment",
                      rationale: "why", nextAction: "fix \(title)", severity: severity, category: .correctness,
                      anchored: true, status: .pending)
    }
}
