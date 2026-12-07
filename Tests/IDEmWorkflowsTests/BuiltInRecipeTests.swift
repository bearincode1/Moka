import XCTest
import IDEmAgents
import IDEmCodeReview
@testable import IDEmWorkflows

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
        // A loop's aggregator turns failing tests into must-fix findings.
        guard case .step(let aggregate)? = try builtInRecipe("feature-pipeline").allNodes.first(where: { $0.id == "code-aggregate" }) else { return XCTFail() }
        XCTAssertTrue(aggregate.prompt.contains("{{run-tests.output}}"), aggregate.prompt)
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
        XCTAssertEqual(code.steps.map(\.id), ["implement", "run-tests", "reviews", "code-aggregate"])
        XCTAssertEqual(code.maxIterations, 3)
        guard case .verdict(.approved, of: "code-aggregate")? = code.stopCondition else { return XCTFail("code-loop stop") }
        guard case .step(let implement) = code.steps[0] else { return XCTFail("implement is not a step") }
        XCTAssertTrue(implement.continueSession)
        guard case .parallel(let reviews) = code.steps[2] else { return XCTFail("reviews is not a parallel") }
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
        try await finish(host, "run-tests", "swift test: 12 passed\nVERDICT: PASSED")
        XCTAssertEqual(reviewer.briefs.first?.checks.map(\.name), ["run-tests"], "the review sees the tests' result")
        try await finish(host, "review-tests", "AC-1 covered.\nVERDICT: APPROVED")
        let aggregate1 = try start(host, "code-aggregate")
        XCTAssertTrue(aggregate1.prompt.contains("<<<output of review-correctness"), aggregate1.prompt)
        XCTAssertTrue(aggregate1.prompt.contains("<<<output of run-tests\nswift test: 12 passed"), aggregate1.prompt)
        XCTAssertTrue(aggregate1.prompt.contains("Crash on empty cart"))
        try await finish(host, "code-aggregate", "Fix the crash.\nVERDICT: CHANGES_REQUESTED")

        // Pass 2: the coder's session continues with the findings; the aggregate approves.
        XCTAssertEqual(host.sends.map(\.id), [implement.id])
        XCTAssertTrue(host.sends[0].prompt.contains("<<<output of code-aggregate\nFix the crash."))
        XCTAssertTrue(host.sends[0].prompt.contains("<<<output of run-tests"), "the coder sees the last test run")
        host.complete(implement.id, "fixed the crash"); await settle()
        try await finish(host, "run-tests", "swift test: 13 passed\nVERDICT: PASSED")
        try await finish(host, "review-tests", "VERDICT: APPROVED")
        try await finish(host, "code-aggregate", "Nothing left.\nVERDICT: APPROVED")

        try await finish(host, "validate", "All tests pass. AC-1: pass\nVERDICT: PASSED")

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(host.starts.map(\.title).map { $0.replacingOccurrences(of: "My run · ", with: "") }, [
            "requirements", "design-draft", "design-review", "plan", "implement", "run-tests", "review-tests",
            "code-aggregate", "run-tests", "review-tests", "code-aggregate", "validate",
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
        try await finish(host, "run-tests", "1 failed: RoundingTest\nVERDICT: FAILED")
        XCTAssertEqual(reviewer.briefs.first?.checks.first?.state, "failed")
        XCTAssertEqual(runner.run(id)?.executions["fix-loop[1]/fix-review"]?.verdict, .changesRequested)
        XCTAssertEqual(host.sends.map(\.id), [fix.id], "the coder's session continues")
        XCTAssertTrue(host.sends[0].prompt.contains("Off by one"))
        XCTAssertTrue(host.sends[0].prompt.contains("1 failed: RoundingTest"), "the coder sees the failing test")
        host.complete(fix.id, "fixed the off-by-one"); await settle()
        try await finish(host, "run-tests", "all passed\nVERDICT: PASSED")
        XCTAssertEqual(runner.run(id)?.executions["fix-loop[2]/fix-review"]?.verdict, .approved)

        try await finish(host, "verify", "Tests pass.\nVERDICT: PASSED")
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(run.executions["verify"]?.verdict, .passed)
        XCTAssertEqual(host.starts.map(\.title),
                       ["My run · analyze", "My run · fix", "My run · run-tests", "My run · run-tests", "My run · verify"])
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
        let (runner, host, _, reviewer, _, _) = makeRunner()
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
        for text in ["## Goal", "## Approach", "## Changes", "## How we'll know it works", "## Risks", "## Questions",
                     "swift test --filter Search"] {
            XCTAssertTrue(plan.prompt.contains(text), text)
        }
        let planText = "## Goal\nCache it.\n## How we'll know it works\nswift test --filter Search passes"
        try await finish(host, "plan", planText)
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
        XCTAssertTrue(runner.approve(id, key: "approve-plan"))
        XCTAssertEqual(runner.run(id)?.approvals.map(\.artifact), ["plan"])
        await settle()

        // Pass 1: the check fails; the builder's session continues with the evidence.
        let build = try start(host, "build")
        XCTAssertFalse(build.readOnly)
        XCTAssertTrue(build.prompt.contains(".idem/specs/my-run/plan.md"))
        try await finish(host, "build", "cached the index")
        let check = try start(host, "check")
        XCTAssertTrue(check.prompt.contains(".idem/specs/my-run/plan.md"))
        XCTAssertTrue(check.prompt.contains("swift test --filter Search"))
        XCTAssertTrue(check.prompt.contains("Do not change any file."), check.prompt)
        try await finish(host, "check", "$ swift test --filter Search\n1 failure\nVERDICT: FAILED")
        XCTAssertEqual(host.sends.map(\.id), [build.id], "the builder's session continues")
        XCTAssertTrue(host.sends[0].prompt.contains("<<<output of check\n$ swift test --filter Search\n1 failure"))
        host.complete(build.id, "fixed the stale entry"); await settle()
        try await finish(host, "check", "$ swift test --filter Search\nall pass\nVERDICT: PASSED")

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(run.executions["build-loop[1]/check"]?.verdict, .failed)
        XCTAssertEqual(run.executions["build-loop[2]/check"]?.verdict, .passed)
        XCTAssertEqual(run.executions["build-loop"]?.pass, 2)
        XCTAssertEqual(run.executions["review"]?.verdict, .approved)
        XCTAssertEqual(reviewer.calls.count, 1)
        XCTAssertEqual(host.starts.map(\.title), [
            "My run · explore", "My run · plan", "My run · build", "My run · check", "My run · check",
        ])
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
        XCTAssertEqual(run.executions["review"]?.verdict, .approved)
        XCTAssertEqual(reviewer.calls.count, 1)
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
        XCTAssertTrue(apply.prompt.contains(".idem/specs/my-run/change.md"))
        try await finish(host, "apply", "Completed tasks: 1.1")
        try await finish(host, "run-tests", "all passed\nVERDICT: PASSED")
        XCTAssertEqual(runner.run(id)?.executions["apply-loop[1]/review"]?.verdict, .changesRequested)
        XCTAssertEqual(host.sends.map(\.id), [apply.id], "the coder's session continues")
        XCTAssertTrue(host.sends[0].prompt.contains("Scenario untested"))
        host.complete(apply.id, "Completed tasks: 1.1 (scenario tested)"); await settle()
        try await finish(host, "run-tests", "all passed\nVERDICT: PASSED")

        let archive = try start(host, "archive")
        XCTAssertFalse(archive.readOnly)
        for text in [".idem/specs/my-run/change.md", "openspec/changes/archive/<YYYY-MM-DD>-<id>/",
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
        XCTAssertTrue(apply.prompt.contains("openspec/changes/add-two-factor/tasks.md"))
        try await finish(host, "apply", "Completed tasks: 1.1")
        try await finish(host, "run-tests", "all passed\nVERDICT: PASSED")

        XCTAssertEqual(commands.calls.last?.command, "openspec archive 'add-two-factor' --yes")
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(run.executions["archive-gate[1]/archive"]?.verdict, .passed)
        XCTAssertEqual(commands.calls.count, 4)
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
        XCTAssertTrue(plan.prompt.contains("Check command (may be empty): \n\nReply with the plan"), plan.prompt)
        XCTAssertTrue(plan.prompt.contains("the check command above if given, else the test command or the exact steps to run"))
        try await finish(host, "plan", "## How we'll know it works\nswift test")
        XCTAssertTrue(runner.approve(id, key: "approve-plan"))
        await settle()
        try await finish(host, "build", "built")

        let check = try start(host, "check")
        XCTAssertTrue(check.prompt.contains("Check command (may be empty; when given, run exactly this): \nReport the command"),
                      check.prompt)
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
