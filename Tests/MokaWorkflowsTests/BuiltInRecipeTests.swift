import XCTest
import MokaAgents
import MokaCodeReview
@testable import MokaWorkflows

@MainActor
final class BuiltInRecipeTests: XCTestCase {
    private static let names = [
        "bugfix", "explore-plan-build", "feature-pipeline", "goal", "investigate", "openspec-change", "openspec-cli", "quick-fix", "tdd",
    ]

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

    /// Every built-in review sees the tests' results: a validator step that runs right before it, named in `checks`.
    func testEveryBuiltInReviewSeesTheTestsRunBeforeIt() throws {
        // Recipes whose loop already ends with a validator step name that one instead of running the tests twice.
        let existing = ["explore-plan-build": "check", "tdd": "green"]
        var reviewed: [String] = []
        for name in Self.names {
            let r = try builtInRecipe(name)
            for node in r.allNodes {
                guard case .review(let rv) = node else { continue }
                reviewed.append(name)
                let expected = existing[name] ?? "run-tests"
                XCTAssertEqual(rv.checks, [expected], "\(name): \(rv.id)")
                guard case .step(let check)? = r.allNodes.first(where: { $0.id == expected }) else { XCTFail("\(name): no step \(expected)"); continue }
                XCTAssertEqual(check.role, "validator", "\(name): \(expected)")
                XCTAssertTrue(RecipeValidator.checkCandidates(for: rv.id, in: r).contains(expected), "\(name): runs before")
            }
        }
        XCTAssertEqual(Set(reviewed), ["bugfix", "explore-plan-build", "feature-pipeline", "openspec-change", "openspec-cli",
                                       "quick-fix", "tdd"])
        // Without an aggregator, feature-pipeline's coder reads both reviews and the tests' result itself.
        guard case .step(let implement)? = try builtInRecipe("feature-pipeline").allNodes.first(where: { $0.id == "implement" }) else { return XCTFail() }
        for ref in ["{{review-correctness.output}}", "{{review-tests.output}}", "{{run-tests.output}}"] {
            XCTAssertTrue(implement.prompt.contains(ref), ref)
        }
    }

    // MARK: - Lean steps

    /// Every step that runs the tests runs the project's test command when there is one, with a long timeout.
    func testTestStepsRunTheProjectCommand() throws {
        let expected = [("quick-fix", "run-tests"), ("feature-pipeline", "run-tests"), ("bugfix", "run-tests"),
                        ("openspec-change", "run-tests"), ("openspec-cli", "run-tests"), ("tdd", "green")]
        for (name, id) in expected {
            guard case .step(let s)? = try builtInRecipe(name).allNodes.first(where: { $0.id == id }) else { XCTFail("\(name): \(id)"); continue }
            XCTAssertEqual(s.command, "{{project.testCommand}}", "\(name): \(id)")
            XCTAssertEqual(s.commandTimeoutSec, 1800, "\(name): \(id)")
            XCTAssertEqual(s.role, "validator", "\(name): \(id) falls back to the validator agent")
        }
        guard case .step(let check)? = try builtInRecipe("explore-plan-build").allNodes.first(where: { $0.id == "check" }) else { return XCTFail() }
        XCTAssertEqual(check.command, "{{checkCommand}}")
        XCTAssertEqual(check.commandTimeoutSec, 1800)
        // Steps that judge stay agents: confirm-red judges why the tests fail.
        guard case .step(let red)? = try builtInRecipe("tdd").allNodes.first(where: { $0.id == "confirm-red" }) else { return XCTFail() }
        XCTAssertNil(red.command)
        // The launch input went: the project's setting replaces it.
        XCTAssertNil(try builtInRecipe("bugfix").inputs["testCommand"])
        XCTAssertNil(try builtInRecipe("tdd").inputs["testCommand"])
        for name in Self.names {
            for node in try builtInRecipe(name).allNodes {
                guard case .step(let s) = node else { continue }
                XCTAssertFalse(s.prompt.contains("{{testCommand}}"), "\(name): \(s.id)")
                XCTAssertFalse(s.prompt.contains("Reply with a short summary of what changed"), "\(name): \(s.id)")
            }
        }
        // Agent steps that run or depend on the tests are told the command.
        let told = [("goal", "check"), ("feature-pipeline", "validate"), ("bugfix", "verify"), ("bugfix", "fix"),
                    ("tdd", "write-test"), ("tdd", "confirm-red"), ("tdd", "implement"), ("quick-fix", "run-tests")]
        for (name, id) in told {
            guard case .step(let s)? = try builtInRecipe(name).allNodes.first(where: { $0.id == id }) else { XCTFail("\(name): \(id)"); continue }
            XCTAssertTrue(s.prompt.contains("Test command: {{project.testCommand}} (empty: use the project's usual one)"), "\(name): \(id)")
        }
    }

    /// The planning steps ask for acceptance criteria in one line format, each naming its check.
    func testPlanningPromptsAskForAcceptanceCriteria() throws {
        for (name, id) in [("quick-fix", "plan"), ("explore-plan-build", "plan"), ("bugfix", "analyze"), ("feature-pipeline", "requirements")] {
            guard case .step(let s)? = try builtInRecipe(name).allNodes.first(where: { $0.id == id }) else { XCTFail("\(name): \(id)"); continue }
            XCTAssertTrue(s.prompt.contains("## Acceptance criteria") || name == "feature-pipeline", "\(name): \(id)")
            XCTAssertTrue(s.prompt.contains("AC-1: <something a person or a test can observe> — check: <"), "\(name): \(id)")
        }
    }

    /// quick-fix and explore-plan-build ask for the same document, word for word.
    func testSharedSpecShapeIsIdentical() throws {
        func plan(_ name: String) throws -> String {
            guard case .step(let s)? = try builtInRecipe(name).allNodes.first(where: { $0.id == "plan" }) else { throw CocoaError(.fileNoSuchFile) }
            return s.prompt
        }
        func block(_ name: String) throws -> String {
            let prompt = try plan(name)
            let start = try XCTUnwrap(prompt.range(of: "# <the change, in at most 8 words>"), name)
            let end = try XCTUnwrap(prompt.range(of: "Leave out Out of scope and Open questions when they are empty."), name)
            return String(prompt[start.lowerBound..<end.upperBound])
        }
        let quick = try block("quick-fix")
        XCTAssertEqual(quick, try block("explore-plan-build"))
        for text in ["## Acceptance criteria", "## Approach", "## Changes", "## Pointers", "## Out of scope", "## Open questions",
                     "2 to 6 acceptance criteria", "names its check", "must keep working", "works correctly", "At most 8 pointers",
                     "line number"] {
            XCTAssertTrue(quick.contains(text), text)
        }
        for name in ["quick-fix", "explore-plan-build"] {
            let prompt = try plan(name)
            XCTAssertTrue(prompt.contains("at most 60 lines"), name)
            XCTAssertFalse(prompt.contains("## Goal"), name)
            XCTAssertFalse(prompt.contains("## Risks"), name)
            XCTAssertFalse(prompt.contains("## Tests"), name)
            XCTAssertFalse(prompt.contains("How we'll know it works"), name)
        }
    }

    /// Later steps name the criteria instead of describing the work again.
    func testDownstreamStepsNameTheCriteria() throws {
        for (name, id, doc) in [("quick-fix", "implement", "{{artifacts.spec}}"), ("explore-plan-build", "build", "{{artifacts.plan}}"),
                                ("bugfix", "fix", "{{artifacts.bugfix}}"), ("feature-pipeline", "implement", "{{artifacts.requirements}}")] {
            guard case .step(let s)? = try builtInRecipe(name).allNodes.first(where: { $0.id == id }) else { XCTFail("\(name): \(id)"); continue }
            XCTAssertTrue(s.prompt.contains("Done means every acceptance criterion in \(doc) holds."), "\(name): \(id)")
            XCTAssertTrue(s.prompt.contains("Name the ids you could not meet on the PROBLEMS line."), "\(name): \(id)")
        }
        let reviewer = try XCTUnwrap(builtInRole("reviewer")).instructions
        XCTAssertTrue(reviewer.contains("acceptance criterion"), reviewer)
        XCTAssertTrue(reviewer.contains("high"), reviewer)
        XCTAssertTrue(reviewer.contains("cite its id"), reviewer)
        XCTAssertTrue(try XCTUnwrap(builtInRole("test-reviewer")).instructions.contains("every acceptance criterion has a test or its stated manual check"))
        for (name, id) in [("feature-pipeline", "validate"), ("bugfix", "verify")] {
            guard case .step(let s)? = try builtInRecipe(name).allNodes.first(where: { $0.id == id }) else { XCTFail("\(name): \(id)"); continue }
            XCTAssertTrue(s.prompt.contains("`AC-n: pass` or `AC-n: fail — <evidence>`"), "\(name): \(id)")
        }
    }

    /// Roles ask for compact results: the contract says the rest.
    func testRolesAskForCompactResults() throws {
        XCTAssertFalse(try XCTUnwrap(builtInRole("coder")).instructions.contains("say what you changed"))
        for id in ["reviewer", "design-reviewer", "test-reviewer"] {
            let text = try XCTUnwrap(builtInRole(id)).instructions
            XCTAssertTrue(text.contains("Report findings only"), id)
            XCTAssertTrue(text.contains("No findings."), id)
        }
        let validator = try XCTUnwrap(builtInRole("validator")).instructions
        XCTAssertTrue(validator.contains("at most 40 lines per failure"), validator)
        XCTAssertNotNil(builtInRole("aggregator"), "the aggregator stays in the library")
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
        XCTAssertEqual(r.steps.map(\.id), ["requirements", "design-loop", "approve-spec", "plan", "validate-gate"])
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

        guard case .loop(let gateLoop) = r.steps[4] else { return XCTFail("validate-gate is not a repeat") }
        XCTAssertEqual(gateLoop.steps.map(\.id), ["code-loop", "validate"], "what does not hold goes back to the coder")
        XCTAssertEqual(gateLoop.maxIterations, 2)
        guard case .verdict(.passed, of: "validate")? = gateLoop.stopCondition else { return XCTFail("validate-gate stop") }

        guard case .loop(let code) = gateLoop.steps[0] else { return XCTFail("code-loop is not a repeat") }
        XCTAssertEqual(code.steps.map(\.id), ["implement", "run-tests", "reviews"], "no aggregator")
        XCTAssertEqual(code.maxIterations, 3)
        guard case .verdict(.approved, of: "reviews")? = code.stopCondition else { return XCTFail("code-loop stop") }
        guard case .step(let implement) = code.steps[0] else { return XCTFail("implement is not a step") }
        XCTAssertTrue(implement.continueSession)
        guard case .parallel(let reviews) = code.steps[2] else { return XCTFail("reviews is not a parallel") }
        XCTAssertEqual(reviews.joinPolicy, .allSettled)
        XCTAssertEqual(reviews.branches.map(\.id), ["review-correctness", "review-tests"])
        guard case .review(let correctness) = reviews.branches[0] else { return XCTFail("review-correctness is not a review") }
        XCTAssertEqual(correctness.role, "reviewer")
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
        try await finish(host, "requirements", "# Requirements\nAC-1: a coupon lowers the total — check: CouponTests")

        try writeArtifact(runner, id, "design.md", "# Design")
        try await finish(host, "design-draft", "wrote design.md")
        try await finish(host, "design-review", "No findings.\nVERDICT: APPROVED")
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))

        XCTAssertTrue(runner.approve(id, key: "approve-spec"))
        XCTAssertEqual(runner.run(id)?.approvals.map(\.artifact), ["requirements", "design"])
        await settle()
        XCTAssertTrue(try start(host, "plan").readOnly)
        try await finish(host, "plan", "# Tasks\n1. Coupon model (AC-1)")

        // Pass 1: the correctness review finds a blocker, so the reviews ask for changes. No test command: an agent runs the tests.
        let implement = try start(host, "implement")
        XCTAssertFalse(implement.readOnly)
        try await finish(host, "implement", "STATUS: done\nCHANGED: Coupon.swift\nPROBLEMS: none")
        let tests = try start(host, "run-tests")
        XCTAssertTrue(tests.prompt.contains("Test command:  (empty: use the project's usual one)"), tests.prompt)
        try await finish(host, "run-tests", "STATUS: done\nswift test: pass\nVERDICT: PASSED")
        XCTAssertEqual(reviewer.briefs.first?.checks.map(\.name), ["run-tests"], "the review sees the tests' result")
        try await finish(host, "review-tests", "No findings.\nVERDICT: APPROVED")
        XCTAssertEqual(runner.run(id)?.executions["validate-gate[1]/code-loop[1]/reviews"]?.verdict, .changesRequested)

        // Pass 2: the coder's session continues with both reviews and the tests' result; the reviews approve.
        XCTAssertEqual(host.sends.map(\.id), [implement.id])
        XCTAssertTrue(host.sends[0].prompt.contains("<<<output of review-correctness"), host.sends[0].prompt)
        XCTAssertTrue(host.sends[0].prompt.contains("Crash on empty cart"))
        XCTAssertTrue(host.sends[0].prompt.contains("<<<output of review-tests\nNo findings."))
        XCTAssertTrue(host.sends[0].prompt.contains("<<<output of run-tests\nSTATUS: done\nswift test: pass"), "the coder sees the last test run")
        host.complete(implement.id, "STATUS: done\nCHANGED: Cart.swift\nPROBLEMS: none"); await settle()
        try await finish(host, "run-tests", "STATUS: done\nswift test: pass\nVERDICT: PASSED")
        try await finish(host, "review-tests", "No findings.\nVERDICT: APPROVED")

        let validate = try start(host, "validate")
        XCTAssertTrue(validate.prompt.contains("`AC-n: pass` or `AC-n: fail — <evidence>`"), validate.prompt)
        try await finish(host, "validate", "STATUS: done\nAC-1: pass\nVERDICT: PASSED")

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(host.starts.map(\.title).map { $0.replacingOccurrences(of: "My run · ", with: "") }, [
            "requirements", "design-draft", "design-review", "plan", "implement", "run-tests", "review-tests",
            "run-tests", "review-tests", "validate",
        ])
        XCTAssertEqual(run.executions["design-loop[1]/design-review"]?.verdict, .approved)
        XCTAssertEqual(run.executions["validate-gate[1]/code-loop[1]/reviews/review-correctness"]?.verdict, .changesRequested)
        XCTAssertEqual(run.executions["validate-gate[1]/code-loop[2]/reviews/review-correctness"]?.verdict, .approved)
        XCTAssertEqual(run.executions["validate-gate[1]/code-loop[2]/reviews"]?.verdict, .approved)
        XCTAssertEqual(run.executions["validate-gate[1]/code-loop"]?.pass, 2)
        XCTAssertEqual(run.executions["validate-gate[1]/validate"]?.verdict, .passed)
        XCTAssertEqual(reviewer.calls.count, 2)
        XCTAssertEqual(try artifact(runner, id, "requirements.md"), "# Requirements\nAC-1: a coupon lowers the total — check: CouponTests")
        XCTAssertEqual(try artifact(runner, id, "tasks.md"), "# Tasks\n1. Coupon model (AC-1)")
    }

    /// With a test command set, a one-pass run starts 7 agent sessions: the tests run as a command.
    func testFeaturePipelineRunsTheProjectsTestCommand() async throws {
        let (runner, host, _, reviewer, commands, _) = makeRunner()
        runner.projectValues = { ["testCommand": "swift build && swift test"] }
        reviewer.results = [.success([])]
        commands.enqueue(CommandResult(exitCode: 0, output: "Executed 12 tests, with 0 failures", timedOut: false))
        let id = try await runner.launch(request(try builtInRecipe("feature-pipeline"), inputs: ["task": "Add coupons"]))
        await settle()
        try await finish(host, "requirements", "# Requirements\nAC-1: a coupon lowers the total — check: CouponTests")
        try writeArtifact(runner, id, "design.md", "# Design")
        try await finish(host, "design-draft", "wrote design.md")
        try await finish(host, "design-review", "No findings.\nVERDICT: APPROVED")
        XCTAssertTrue(runner.approve(id, key: "approve-spec"))
        await settle()
        try await finish(host, "plan", "# Tasks\n1. Coupon model (AC-1)")
        try await finish(host, "implement", "STATUS: done\nCHANGED: Coupon.swift\nPROBLEMS: none")
        try await waitFor("review-tests") { host.starts.contains { $0.title == "My run · review-tests" } }
        XCTAssertEqual(commands.calls.map(\.command), ["swift build && swift test"])
        XCTAssertEqual(commands.calls.map(\.timeoutSec), [1800])
        XCTAssertEqual(reviewer.briefs.first?.checks.first?.state, "passed")
        try await finish(host, "review-tests", "No findings.\nVERDICT: APPROVED")

        let validate = try start(host, "validate")
        XCTAssertTrue(validate.prompt.contains("Test command: swift build && swift test (empty: use the project's usual one)"), validate.prompt)
        try await finish(host, "validate", "STATUS: done\nAC-1: pass\nVERDICT: PASSED")

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(run.executions["validate-gate[1]/code-loop[1]/run-tests"]?.verdict, .passed)
        XCTAssertEqual(host.starts.map(\.title).map { $0.replacingOccurrences(of: "My run · ", with: "") }, [
            "requirements", "design-draft", "design-review", "plan", "implement", "review-tests", "validate",
        ])
    }

    /// With a test command set, a one-pass quick-fix starts 2 agent sessions: plan and implement.
    func testQuickFixRunsTheProjectsTestCommand() async throws {
        let (runner, host, _, reviewer, commands, _) = makeRunner()
        runner.projectValues = { ["testCommand": "make test"] }
        reviewer.results = [.success([])]
        let id = try await runner.launch(request(try builtInRecipe("quick-fix"), inputs: ["task": "Trim the search query"]))
        await settle()
        try await finish(host, "plan", "# Trim the query\n## Acceptance criteria\n- AC-1: x — check: y")
        XCTAssertTrue(runner.approve(id, key: "approve-spec"))
        await settle()
        try await finish(host, "implement", "STATUS: done\nCHANGED: Search.swift\nPROBLEMS: none")
        try await waitFor("the run to end") { runner.run(id)?.status == .completed }
        XCTAssertEqual(commands.calls.map(\.command), ["make test"])
        XCTAssertEqual(host.starts.map(\.title), ["My run · plan", "My run · implement"])
        XCTAssertEqual(runner.run(id)?.executions["code-loop[1]/review"]?.verdict, .approved)
    }

    func testQuickFixMirrorsFlows() async throws {
        let (runner, host, _, reviewer, _, _) = makeRunner()
        let id = try await runner.launch(request(try builtInRecipe("quick-fix"), inputs: ["task": "Trim the search query"]))
        await settle()

        let plan = try start(host, "plan")
        XCTAssertTrue(plan.readOnly)
        for heading in ["# <the change", "## Acceptance criteria", "## Approach", "## Changes", "## Pointers", "## Out of scope",
                        "## Open questions", "## Questions"] {
            XCTAssertTrue(plan.prompt.contains(heading), heading)
        }
        XCTAssertTrue(plan.prompt.contains("Trim the search query"))
        let spec = "# Trim the search query\nQueries match without surrounding spaces.\n## Acceptance criteria\n- AC-1: \" a \" finds a — check: SearchTests\n## Changes\nSearch.swift"
        try await finish(host, "plan", spec)
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
        XCTAssertTrue(runner.approve(id, key: "approve-spec"))
        XCTAssertEqual(runner.run(id)?.approvals.map(\.artifact), ["spec"])
        await settle()

        let implement = try start(host, "implement")
        XCTAssertFalse(implement.readOnly)
        XCTAssertTrue(implement.prompt.contains("Done means every acceptance criterion in .moka/specs/my-run/spec.md holds."), implement.prompt)
        try await finish(host, "implement", "trimmed")
        try await finish(host, "run-tests", "swift test: all passed\nVERDICT: PASSED")

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(reviewer.calls.count, 1)
        XCTAssertEqual(reviewer.briefs.first?.checks.first?.state, "passed")
        XCTAssertEqual(run.executions["code-loop[1]/review"]?.verdict, .approved)
        XCTAssertEqual(run.executions["code-loop"]?.pass, 1)
        XCTAssertEqual(host.starts.map(\.title), ["My run · plan", "My run · implement", "My run · run-tests"])
        XCTAssertEqual(try artifact(runner, id, "spec.md"), spec)
    }

    func testBugfixReproducesThenFixesUntilApproved() async throws {
        let (runner, host, _, reviewer, _, _) = makeRunner()
        reviewer.results = [.success([finding(.medium, "Off by one")]), .success([])]
        let id = try await runner.launch(request(try builtInRecipe("bugfix"), inputs: ["bug": "Totals are off by a cent"]))
        await settle()

        let analyze = try start(host, "analyze")
        XCTAssertTrue(analyze.readOnly)
        for section in ["Current behavior", "Expected behavior", "Unchanged behavior", "Root cause", "## Acceptance criteria", "## Questions"] {
            XCTAssertTrue(analyze.prompt.contains(section), section)
        }
        try await finish(host, "analyze", "## Current behavior\n…\n## Root cause\nRounding.")
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
        XCTAssertTrue(runner.approve(id, key: "approve-bugfix"))
        XCTAssertEqual(runner.run(id)?.approvals.map(\.artifact), ["bugfix"])
        await settle()

        // Pass 1: the tests fail, so the coder goes on before anything is reviewed.
        let fix = try start(host, "fix")
        XCTAssertTrue(fix.prompt.contains("failing test"), fix.prompt)
        try await finish(host, "fix", "added a failing test, then fixed the rounding")
        try await finish(host, "run-tests", "1 failed: RoundingTest\nVERDICT: FAILED")
        XCTAssertEqual(runner.run(id)?.executions["verify-loop[1]/fix-loop[1]/fix-review"]?.verdict, .changesRequested)
        XCTAssertTrue(reviewer.calls.isEmpty)
        XCTAssertEqual(host.sends.map(\.id), [fix.id], "the coder's session continues")
        XCTAssertTrue(host.sends[0].prompt.contains("1 failed: RoundingTest"), "the coder sees the failing test")
        // Pass 2: the review asks for changes. Pass 3: it approves.
        host.complete(fix.id, "fixed the rounding everywhere"); await settle()
        try await finish(host, "run-tests", "all passed\nVERDICT: PASSED")
        XCTAssertEqual(runner.run(id)?.executions["verify-loop[1]/fix-loop[2]/fix-review"]?.verdict, .changesRequested)
        XCTAssertTrue(host.sends[1].prompt.contains("Off by one"))
        host.complete(fix.id, "fixed the off-by-one"); await settle()
        try await finish(host, "run-tests", "all passed\nVERDICT: PASSED")
        XCTAssertEqual(runner.run(id)?.executions["verify-loop[1]/fix-loop[3]/fix-review"]?.verdict, .approved)

        // A criterion that does not hold goes back to the coder, not to the validator again.
        try await finish(host, "verify", "AC-1: pass\nAC-2: fail — refunds are off by a cent\nVERDICT: FAILED")
        XCTAssertEqual(host.sends.map(\.id), [fix.id, fix.id, fix.id])
        XCTAssertTrue(host.sends[2].prompt.contains("AC-2: fail — refunds are off by a cent"), host.sends[2].prompt)
        host.complete(fix.id, "fixed the refunds"); await settle()
        try await finish(host, "run-tests", "all passed\nVERDICT: PASSED")
        try await finish(host, "verify", "AC-1: pass\nAC-2: pass\nVERDICT: PASSED")
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .completed)
        XCTAssertNil(run.unresolved)
        XCTAssertEqual(run.executions["verify-loop[2]/verify"]?.verdict, .passed)
        XCTAssertEqual(reviewer.calls.count, 3)
        XCTAssertEqual(Set(host.starts.map(\.title)), ["My run · analyze", "My run · fix", "My run · run-tests", "My run · verify"])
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

    func testExplorePlanBuildBuildsUntilThePlansCheckPasses() async throws {
        let (runner, host, _, reviewer, commands, _) = makeRunner()
        commands.enqueue(CommandResult(exitCode: 1, output: "Test Case 'SearchTests.testCache' failed\n1 failure", timedOut: false))
        commands.enqueue(CommandResult(exitCode: 0, output: "all pass", timedOut: false))
        let inputs = ["task": "Cache the search index", "checkCommand": "swift test --filter Search"]
        let id = try await runner.launch(request(try builtInRecipe("explore-plan-build"), inputs: inputs))
        await settle()

        let explore = try start(host, "explore")
        XCTAssertTrue(explore.readOnly)
        XCTAssertTrue(explore.prompt.contains("Cache the search index"))
        XCTAssertTrue(explore.prompt.contains("Do not write or change code"), explore.prompt)
        try await finish(host, "explore", "The index is rebuilt on every query (Search.swift:12).")

        let plan = try start(host, "plan")
        XCTAssertTrue(plan.readOnly)
        XCTAssertTrue(plan.prompt.contains("<<<output of explore\nThe index is rebuilt"), plan.prompt)
        for text in ["## Acceptance criteria", "## Approach", "## Changes", "## Pointers", "## Questions", "swift test --filter Search"] {
            XCTAssertTrue(plan.prompt.contains(text), text)
        }
        let planText = "# Cache the search index\n## Acceptance criteria\n- AC-1: cached — check: swift test --filter Search"
        try await finish(host, "plan", planText)
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
        XCTAssertTrue(runner.approve(id, key: "approve-plan"))
        XCTAssertEqual(runner.run(id)?.approvals.map(\.artifact), ["plan"])
        await settle()

        // Pass 1: the check command fails; the builder's session continues with its digest.
        let build = try start(host, "build")
        XCTAssertFalse(build.readOnly)
        XCTAssertTrue(build.prompt.contains("Done means every acceptance criterion in .moka/specs/my-run/plan.md holds."), build.prompt)
        try await finish(host, "build", "STATUS: done\nCHANGED: Search.swift\nPROBLEMS: none")
        try await waitFor("the builder's second turn") { host.sends.count == 1 }
        XCTAssertEqual(host.sends.map(\.id), [build.id], "the builder's session continues")
        XCTAssertTrue(host.sends[0].prompt.contains("<<<output of check\nfailed (exit 1) · swift test --filter Search"), host.sends[0].prompt)
        XCTAssertTrue(host.sends[0].prompt.contains("SearchTests.testCache' failed"))
        host.complete(build.id, "STATUS: done\nCHANGED: Search.swift\nPROBLEMS: none")
        try await waitFor("the run to end") { runner.run(id)?.status == .completed }

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(commands.calls.map(\.command), ["swift test --filter Search", "swift test --filter Search"])
        XCTAssertEqual(run.executions["build-loop[1]/check"]?.verdict, .failed)
        XCTAssertEqual(run.executions["build-loop[2]/check"]?.verdict, .passed)
        XCTAssertEqual(run.executions["build-loop"]?.pass, 2)
        XCTAssertEqual(run.executions["build-loop[1]/review"]?.verdict, .changesRequested)
        XCTAssertEqual(run.executions["build-loop[2]/review"]?.verdict, .approved)
        XCTAssertEqual(reviewer.calls.count, 1, "not while the check fails")
        XCTAssertEqual(host.starts.map(\.title), ["My run · explore", "My run · plan", "My run · build"], "no session for the check")
        XCTAssertEqual(try artifact(runner, id, "plan.md"), planText)
    }

    func testTddConfirmsRedThenImplementsUntilGreen() async throws {
        let (runner, host, _, reviewer, _, _) = makeRunner()
        let id = try await runner.launch(request(try builtInRecipe("tdd"), inputs: ["behavior": "Empty carts cost nothing"]))
        await settle()

        let write = try start(host, "write-test")
        XCTAssertFalse(write.readOnly)
        XCTAssertTrue(write.prompt.contains("Empty carts cost nothing"))
        try await finish(host, "write-test", "Added CartTests.testEmptyCart; run: swift test --filter CartTests")
        let red = try start(host, "confirm-red")
        XCTAssertTrue(red.prompt.contains("PASSED here means"), red.prompt)
        XCTAssertTrue(red.prompt.contains(
            "End with VERDICT: PASSED only if the new tests fail for the expected reason; otherwise VERDICT: FAILED."))
        XCTAssertTrue(red.prompt.contains("<<<output of write-test\nAdded CartTests.testEmptyCart"))
        try await finish(host, "confirm-red", "testEmptyCart fails: expected 0, got 5.\nVERDICT: PASSED")

        // Pass 1 of the implement loop is still red; the implementer's session continues with the evidence.
        let implement = try start(host, "implement")
        XCTAssertFalse(implement.readOnly)
        XCTAssertTrue(implement.prompt.contains("Empty carts cost nothing"))
        try await finish(host, "implement", "totals start at zero")
        XCTAssertTrue(try start(host, "green").prompt.contains("Do not change any file."))
        try await finish(host, "green", "testEmptyCart passes; testDiscount fails.\nVERDICT: FAILED")
        XCTAssertEqual(host.sends.map(\.id), [implement.id], "the implementer's session continues")
        XCTAssertTrue(host.sends[0].prompt.contains("<<<output of green\ntestEmptyCart passes; testDiscount fails."))
        host.complete(implement.id, "fixed the discount"); await settle()
        try await finish(host, "green", "All tests pass.\nVERDICT: PASSED")

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(run.executions["red-loop[1]/confirm-red"]?.verdict, .passed)
        XCTAssertEqual(run.executions["red-loop"]?.pass, 1)
        XCTAssertEqual(run.executions["implement-loop[1]/green"]?.verdict, .failed)
        XCTAssertEqual(run.executions["implement-loop[2]/green"]?.verdict, .passed)
        XCTAssertEqual(run.executions["implement-loop"]?.pass, 2)
        XCTAssertEqual(run.executions["implement-loop[2]/review"]?.verdict, .approved)
        XCTAssertEqual(reviewer.calls.count, 1, "not while a test fails")
        XCTAssertEqual(host.starts.map(\.title), [
            "My run · write-test", "My run · confirm-red", "My run · implement", "My run · green", "My run · green",
        ])
    }

    func testTddSendsTheTestWriterBackOnceWhenTheRedCheckFails() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(try builtInRecipe("tdd"), inputs: ["behavior": "Empty carts cost nothing"]))
        await settle()

        let write = try start(host, "write-test")
        try await finish(host, "write-test", "Added testEmptyCart")
        try await finish(host, "confirm-red", "testEmptyCart already passes.\nVERDICT: FAILED")
        XCTAssertEqual(host.sends.map(\.id), [write.id], "the test writer's session continues")
        XCTAssertTrue(host.sends[0].prompt.contains("<<<output of confirm-red\ntestEmptyCart already passes."))
        XCTAssertNil(host.starts.first { $0.title == "My run · implement" }, "nothing is implemented on a failed red check")

        // A second failure stops at the cap: the user decides.
        host.complete(write.id, "tightened testEmptyCart"); await settle()
        try await finish(host, "confirm-red", "Compile error in CartTests.\nVERDICT: FAILED")
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .needsUser(.loopCap))
        XCTAssertEqual(run.executions["red-loop[1]/confirm-red"]?.verdict, .failed)
        XCTAssertEqual(run.executions["red-loop[2]/confirm-red"]?.verdict, .failed)
        XCTAssertEqual(run.executions["red-loop"]?.pass, 2)
        XCTAssertNil(host.starts.first { $0.title == "My run · implement" })
    }

    func testOpenSpecChangeProposesAppliesAndArchives() async throws {
        let (runner, host, _, reviewer, _, _) = makeRunner()
        reviewer.results = [.success([finding(.high, "Scenario untested")]), .success([])]
        let id = try await runner.launch(request(try builtInRecipe("openspec-change"), inputs: ["change": "Add two-factor login"]))
        await settle()

        let explore = try start(host, "explore")
        XCTAssertTrue(explore.readOnly)
        XCTAssertTrue(explore.prompt.contains("Add two-factor login"))
        XCTAssertTrue(explore.prompt.contains("openspec/specs/"))
        try await finish(host, "explore", "No openspec/ folder yet. Login lives in Auth.swift:10.")

        let propose = try start(host, "propose")
        XCTAssertTrue(propose.readOnly)
        XCTAssertTrue(propose.prompt.hasPrefix(try XCTUnwrap(builtInRole("change-proposer")).instructions), "the change proposer writes it")
        XCTAssertTrue(propose.prompt.contains("If a change id is given, use it exactly."))
        XCTAssertTrue(propose.prompt.contains("Do not write it yet."), "propose always asks its questions first")
        for text in ["<<<output of explore\nNo openspec/ folder yet.", "## Questions", "Change id:", "# Proposal", "# Design",
                     "# Tasks", "# Spec delta: <capability>", "## ADDED Requirements", "## MODIFIED Requirements",
                     "## REMOVED Requirements", "### Requirement:", "#### Scenario:", "- **WHEN**", "- **THEN**"] {
            XCTAssertTrue(propose.prompt.contains(text), text)
        }
        let change = """
            Change id: add-two-factor
            # Proposal
            ## Why
            Passwords alone are weak.
            # Design
            A code step after the password.
            # Tasks
            ## 1. Login
            - [ ] 1.1 Ask for a code
            # Spec delta: auth
            ## ADDED Requirements
            ### Requirement: Two-factor login
            The system SHALL ask for a one-time code after the password.
            #### Scenario: Code accepted
            - **WHEN** the code is right
            - **THEN** the user is signed in
            """
        try await finish(host, "propose", change)
        XCTAssertEqual(try artifact(runner, id, "change.md"), change)
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
        XCTAssertTrue(runner.approve(id, key: "approve-change"))
        XCTAssertEqual(runner.run(id)?.approvals.map(\.artifact), ["change"])
        await settle()

        // Pass 1: the review asks for changes; the coder's session continues with them.
        let apply = try start(host, "apply")
        XCTAssertFalse(apply.readOnly)
        XCTAssertTrue(apply.prompt.contains(".moka/specs/my-run/change.md"))
        XCTAssertTrue(apply.prompt.contains("you may instead reply"), "apply may ask when the change is unclear")
        try await finish(host, "apply", "Completed tasks: 1.1")
        try await finish(host, "run-tests", "all passed\nVERDICT: PASSED")
        XCTAssertEqual(runner.run(id)?.executions["apply-loop[1]/review"]?.verdict, .changesRequested)
        XCTAssertEqual(host.sends.map(\.id), [apply.id], "the coder's session continues")
        XCTAssertTrue(host.sends[0].prompt.contains("Scenario untested"))
        host.complete(apply.id, "Completed tasks: 1.1 (scenario tested)"); await settle()
        try await finish(host, "run-tests", "all passed\nVERDICT: PASSED")

        let archive = try start(host, "archive")
        XCTAssertFalse(archive.readOnly)
        for text in [".moka/specs/my-run/change.md", "openspec/changes/archive/<YYYY-MM-DD>-<id>/",
                     "openspec/specs/<capability>/spec.md", "<<<output of apply\nCompleted tasks: 1.1 (scenario tested)",
                     "the rest left - [ ]", "the task items left open"] {
            XCTAssertTrue(archive.prompt.contains(text), text)
        }
        XCTAssertFalse(archive.prompt.contains("every item checked"), "only the items apply reported done are checked")
        try await finish(host, "archive", "Wrote openspec/changes/archive/2026-12-06-add-two-factor/ and openspec/specs/auth/spec.md")

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(run.executions["apply-loop[2]/review"]?.verdict, .approved)
        XCTAssertEqual(run.executions["apply-loop"]?.pass, 2)
        XCTAssertEqual(reviewer.calls.count, 2)
        XCTAssertEqual(reviewer.briefs.map(\.previousReview), [nil, reviewer.calls[0].key], "the second pass checks what the first one found")
        XCTAssertEqual(host.starts.map(\.title), ["My run · explore", "My run · propose", "My run · apply", "My run · run-tests",
                                                 "My run · run-tests", "My run · archive"])
    }

    func testOpenSpecCliWritesTheChangeValidatesItAndArchivesWithTheCli() async throws {
        let (runner, host, _, reviewer, commands, _) = makeRunner()
        reviewer.results = [.success([])]
        commands.enqueue(CommandResult(exitCode: 0, output: "2.3.0", timedOut: false))            // setup
        commands.enqueue(CommandResult(exitCode: 1, output: "auth: Requirement \"Codes expire\" has no scenario",
                                       timedOut: false))                                          // validate, pass 1
        commands.enqueue(CommandResult(exitCode: 0, output: "Change 'add-two-factor' is valid", timedOut: false))
        commands.enqueue(CommandResult(exitCode: 0, output: "Archived as 2026-12-06-add-two-factor", timedOut: false))
        let id = try await runner.launch(request(try builtInRecipe("openspec-cli"),
                                                 inputs: ["change": "Add two-factor login", "changeId": "add-two-factor"]))
        await settle()
        XCTAssertEqual(commands.calls.first?.command, "openspec --version && { [ -d openspec ] || openspec init --tools none; }")

        try await finish(host, "explore", "Login lives in Auth.swift:10.")

        // The change writer writes the real OpenSpec files, with write access, and changes no code.
        let propose = try start(host, "propose")
        XCTAssertFalse(propose.readOnly)
        XCTAssertTrue(propose.prompt.hasPrefix(try XCTUnwrap(builtInRole("change-writer")).instructions))
        XCTAssertTrue(propose.prompt.contains("Do not write it yet."), "the change writer always asks its questions first")
        for text in ["openspec/changes/add-two-factor/", "## ADDED Requirements", "#### Scenario:", "## Purpose",
                     "Write proposal to openspec/changes/add-two-factor/proposal.md"] {
            XCTAssertTrue(propose.prompt.contains(text), text)
        }
        let worktree = try XCTUnwrap(runner.run(id)?.worktree)
        let change = worktree + "/openspec/changes/add-two-factor"
        try FileManager.default.createDirectory(atPath: change, withIntermediateDirectories: true)
        for file in ["proposal.md", "design.md", "tasks.md"] {
            try "# \(file)".write(toFile: change + "/" + file, atomically: true, encoding: .utf8)
        }
        try await finish(host, "propose", "Wrote the change.")

        // `openspec validate --strict` fails once: its output goes back to the same writer session.
        XCTAssertEqual(commands.calls[1].command, "openspec validate 'add-two-factor' --strict --no-interactive")
        XCTAssertEqual(commands.calls[1].cwd, worktree)
        XCTAssertEqual(host.sends.map(\.id), [propose.id], "the change writer's session continues")
        XCTAssertTrue(host.sends[0].prompt.contains("has no scenario"))
        host.complete(propose.id, "Added the scenario."); await settle()
        XCTAssertEqual(runner.run(id)?.executions["propose-loop[2]/validate"]?.verdict, .passed)

        // The gate shows the three real files.
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
        XCTAssertTrue(runner.approve(id, key: "approve-change"))
        XCTAssertEqual(runner.run(id)?.approvals.map(\.artifact).sorted(), ["design", "proposal", "tasks"])
        await settle()

        let apply = try start(host, "apply")
        XCTAssertFalse(apply.readOnly)
        XCTAssertTrue(apply.prompt.contains("Mark each item you finish - [x] in tasks.md"))
        XCTAssertTrue(apply.prompt.contains("you may instead reply"), "apply may ask when the change is unclear")
        XCTAssertTrue(apply.prompt.contains("openspec/changes/add-two-factor/tasks.md"))
        try await finish(host, "apply", "Completed tasks: 1.1")
        try await finish(host, "run-tests", "all passed\nVERDICT: PASSED")

        XCTAssertEqual(commands.calls.last?.command, "openspec archive 'add-two-factor' --yes")
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(run.executions["archive-gate[1]/archive"]?.verdict, .passed)
        XCTAssertEqual(commands.calls.count, 4)
    }

    func testOpenSpecCliWithoutAChangeIdUsesTheRunsName() async throws {
        let (runner, host, _, _, commands, _) = makeRunner()
        commands.enqueue(CommandResult(exitCode: 0, output: "2.3.0", timedOut: false))
        commands.enqueue(CommandResult(exitCode: 0, output: "valid", timedOut: false))
        let r = try builtInRecipe("openspec-cli")
        XCTAssertFalse(r.inputs["changeId"]?.required ?? true, "the change id is optional")
        let id = try await runner.launch(request(r, inputs: ["change": "Add dark mode"]))
        await settle()
        try await finish(host, "explore", "Explored.")
        let propose = try start(host, "propose")
        XCTAssertTrue(propose.prompt.contains("openspec/changes/my-run/"), "the run \"My run\" names the change")
        let change = try XCTUnwrap(runner.run(id)?.worktree) + "/openspec/changes/my-run"
        try FileManager.default.createDirectory(atPath: change, withIntermediateDirectories: true)
        for file in ["proposal.md", "design.md", "tasks.md"] {
            try "# \(file)".write(toFile: change + "/" + file, atomically: true, encoding: .utf8)
        }
        try await finish(host, "propose", "Wrote the change.")
        XCTAssertEqual(commands.calls.count, 2)
        XCTAssertEqual(commands.calls.last?.command, "openspec validate 'my-run' --strict --no-interactive")
        XCTAssertEqual(runner.run(id)?.artifacts["proposal"], "openspec/changes/my-run/proposal.md")
    }

    func testEveryPlanningStepMayAskWhenInDoubt() throws {
        let planning: [String: [String]] = [
            "quick-fix": ["plan"], "explore-plan-build": ["plan"], "bugfix": ["analyze"],
            "feature-pipeline": ["requirements", "design-draft", "plan"], "tdd": ["write-test"],
            "openspec-change": ["propose", "apply"], "openspec-cli": ["propose", "apply"],
        ]
        for (name, ids) in planning {
            let r = try builtInRecipe(name)
            for id in ids {
                guard case .step(let s)? = r.node(id) else { XCTFail("\(name)/\(id)"); continue }
                XCTAssertTrue(s.allowQuestions, "\(name)/\(id) asks when in doubt")
            }
        }
    }

    func testOpenSpecCliPausesWhenTheCliIsMissing() async throws {
        let (runner, host, _, _, commands, _) = makeRunner()
        commands.enqueue(CommandResult(exitCode: 127, output: "openspec: command not found", timedOut: false))
        let id = try await runner.launch(request(try builtInRecipe("openspec-cli"),
                                                 inputs: ["change": "Add two-factor login", "changeId": "add-two-factor"]))
        await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.loopCap), "the user installs the CLI, then runs one more pass")
        XCTAssertTrue(host.starts.isEmpty, "no agent turn is spent before the CLI is there")
    }

    func testExplorePlanBuildReadsSensiblyWithoutACheckCommand() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(try builtInRecipe("explore-plan-build"), inputs: ["task": "Cache the search index"]))
        await settle()
        try await finish(host, "explore", "Explored.")

        let plan = try start(host, "plan")
        XCTAssertTrue(plan.prompt.contains("Check command (may be empty): \n"), plan.prompt)
        XCTAssertTrue(plan.prompt.contains("the check command above if given"), plan.prompt)
        try await finish(host, "plan", "# Cache it\n## Acceptance criteria\n- AC-1: cached — check: swift test")
        XCTAssertTrue(runner.approve(id, key: "approve-plan"))
        await settle()
        try await finish(host, "build", "built")

        // No check command: the validator agent runs each criterion's check.
        let check = try start(host, "check")
        XCTAssertTrue(check.prompt.contains("Run the check of each acceptance criterion in .moka/specs/my-run/plan.md"), check.prompt)
        XCTAssertTrue(check.prompt.contains("Test command:  (empty: use the project's usual one)"), check.prompt)
        XCTAssertNil(runner.run(id)?.executions["build-loop[1]/check"]?.error, "an empty input renders without an error")
    }

    func testTddRedCheckFailingOnceThenPassingGoesOnToImplement() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(try builtInRecipe("tdd"), inputs: ["behavior": "Empty carts cost nothing"]))
        await settle()

        let write = try start(host, "write-test")
        try await finish(host, "write-test", "Added testEmptyCart")
        try await finish(host, "confirm-red", "Compile error in CartTests.\nVERDICT: FAILED")
        XCTAssertEqual(host.sends.map(\.id), [write.id], "the test writer's session continues")
        host.complete(write.id, "Added a stub so testEmptyCart compiles"); await settle()
        try await finish(host, "confirm-red", "testEmptyCart fails: expected 0, got 5.\nVERDICT: PASSED")

        let implement = try start(host, "implement")
        XCTAssertTrue(implement.prompt.contains("<<<output of write-test\nAdded a stub so testEmptyCart compiles"), implement.prompt)
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .running)
        XCTAssertEqual(run.executions["red-loop[1]/confirm-red"]?.verdict, .failed)
        XCTAssertEqual(run.executions["red-loop[2]/confirm-red"]?.verdict, .passed)
        XCTAssertEqual(run.executions["red-loop"]?.pass, 2)
    }

    // MARK: - Helpers

    private func waitFor(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            await settle()
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("timed out waiting for \(what)")
    }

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
        try XCTUnwrap(runner.run(id)?.worktree) + "/.moka/specs/my-run/" + file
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
