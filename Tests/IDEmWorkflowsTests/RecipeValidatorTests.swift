import XCTest
@testable import IDEmWorkflows

final class RecipeValidatorTests: XCTestCase {
    private let roles: [WorkflowRole] = (try? BuiltInResources.roles()) ?? []
    private func builtInRole(_ id: String) -> WorkflowRole? { roles.first { $0.id == id } }

    // MARK: Helpers

    private func recipe(_ nodes: [WorkflowNode], inputs: [String: WorkflowInput] = [:]) -> WorkflowRecipe {
        WorkflowRecipe(version: 1, name: "t", description: nil, inputs: inputs, steps: nodes)
    }
    private func recipe(_ nodes: WorkflowNode...) -> WorkflowRecipe { recipe(nodes) }

    private func step(_ id: String, role: String = "planner", prompt: String = "",
                      artifacts: [String: String] = [:]) -> WorkflowNode {
        .step(StepNode(id: id, role: role, prompt: prompt, artifacts: artifacts))
    }
    private func loop(_ id: String, max: Int, until: StopCondition? = nil, _ nodes: WorkflowNode...) -> WorkflowNode {
        .loop(RepeatNode(id: id, steps: nodes, maxIterations: max, stopCondition: until))
    }
    private func parallel(_ id: String, _ nodes: WorkflowNode...) -> WorkflowNode {
        .parallel(ParallelNode(id: id, branches: nodes))
    }
    private func command(_ id: String, run: String = "true") -> WorkflowNode {
        .command(CommandNode(id: id, run: run))
    }
    private func approval(_ id: String, _ artifacts: [String], revise: String) -> WorkflowNode {
        .approval(ApprovalNode(id: id, artifacts: artifacts, reviseStep: revise))
    }
    private func nested(depth: Int) -> WorkflowRecipe {
        var node = step("leaf")
        for i in stride(from: depth - 1, through: 1, by: -1) {
            node = .sequence(SequenceNode(id: "s\(i)", steps: [node]))
        }
        return recipe(node)
    }
    private func errors(_ r: WorkflowRecipe) -> [ValidationIssue] {
        RecipeValidator.validate(r, role: builtInRole).filter { $0.severity == .error }
    }

    private func featureLike() -> WorkflowRecipe {
        recipe([
            step("requirements", role: "spec-writer", prompt: "Write requirements for {{task}}",
                 artifacts: ["req": "{{run.dir}}/requirements.md"]),
            loop("design-loop", max: 3, until: .verdict(.approved, of: "design-review"),
                 step("design", role: "designer", prompt: "Design from {{artifacts.req}}. Feedback: {{design-review.output}}",
                      artifacts: ["design": "design.md"]),
                 step("design-review", role: "design-reviewer", prompt: "Review {{previous.output}}")),
            approval("approve", ["req", "design"], revise: "design"),
            loop("code-loop", max: 3, until: .verdict(.approved, of: "aggregate"),
                 step("implement", role: "coder", prompt: "Implement {{artifacts.design}} (pass {{loop.iteration}}/{{loop.max}}). Notes: {{aggregate.output}}"),
                 parallel("reviews",
                          step("review-a", role: "reviewer", prompt: "Review the change"),
                          step("review-b", role: "test-reviewer", prompt: "Review the tests")),
                 step("aggregate", role: "aggregator", prompt: "{{review-a.output}} {{review-b.output}}")),
        ], inputs: ["task": WorkflowInput(kind: .prompt, required: true)])
    }

    // MARK: Tests

    func testBuiltInRolesLoad() { XCTAssertFalse(roles.isEmpty) }

    func testValidRecipeHasNoIssues() {
        XCTAssertEqual(RecipeValidator.validate(featureLike(), role: builtInRole), [])
    }
    func testUnsupportedVersion() {
        var r = recipe(step("a")); r.version = 2
        let e = errors(r); XCTAssertEqual(e.count, 1); XCTAssertNil(e.first?.nodeID)
    }
    func testDuplicateIDs() { XCTAssertEqual(errors(recipe(step("a"), step("a"))).first?.nodeID, "a") }
    func testBadIDFormat() { XCTAssertEqual(errors(recipe(step("A b"))).first?.nodeID, "A b") }
    func testIDHyphenRules() {
        for bad in ["a--b", "-a", "a-"] { XCTAssertEqual(errors(recipe(step(bad))).first?.nodeID, bad, bad) }
        for good in ["code-loop", "step-3"] { XCTAssertTrue(errors(recipe(step(good))).isEmpty, good) }
    }
    func testReservedIDs() {
        for id in ["previous", "artifacts", "run", "loop", "steps"] {
            XCTAssertEqual(errors(recipe(step(id))).first?.nodeID, id)
        }
    }
    func testTooManySteps() {
        XCTAssertFalse(errors(recipe(Array(repeating: 0, count: 51).enumerated().map { step("s\($0.offset)") })).isEmpty)
        XCTAssertTrue(errors(recipe(Array(repeating: 0, count: 50).enumerated().map { step("s\($0.offset)") })).isEmpty)
    }
    func testTooDeep() {
        XCTAssertFalse(errors(nested(depth: 9)).isEmpty)
        XCTAssertTrue(errors(nested(depth: 8)).isEmpty)
    }
    func testRepeatBounds() {
        XCTAssertEqual(errors(recipe(loop("l", max: 0, step("a")))).first?.nodeID, "l")
        XCTAssertEqual(errors(recipe(loop("l", max: 51, step("a")))).first?.nodeID, "l")
        XCTAssertTrue(errors(recipe(loop("l", max: 50, step("a")))).isEmpty)
    }
    func testStopConditionOfMustBeInBody() {
        XCTAssertEqual(errors(recipe(step("x"), loop("l", max: 2, until: .verdict(.approved, of: "x"), step("a")))).first?.nodeID, "l")
        XCTAssertEqual(errors(recipe(loop("l", max: 2, until: .containsText("ok", of: "nope"), step("a")))).first?.nodeID, "l")
        XCTAssertTrue(errors(recipe(loop("l", max: 2, until: .verdict(.approved, of: "a"), step("a")))).isEmpty)
    }
    func testUndeclaredInput() { XCTAssertEqual(errors(recipe(step("a", prompt: "{{task}}"))).first?.nodeID, "a") }
    func testDeclaredInputIsFine() {
        let r = recipe([step("a", prompt: "{{task}}")], inputs: ["task": WorkflowInput(kind: .string)])
        XCTAssertTrue(errors(r).isEmpty)
    }
    func testUnknownNodeReference() { XCTAssertEqual(errors(recipe(step("a", prompt: "{{ghost.output}}"))).first?.nodeID, "a") }
    func testForwardReferenceOutsideLoopIsError() {
        XCTAssertEqual(errors(recipe(step("a", prompt: "{{b.output}}"), step("b"))).first?.nodeID, "a")
    }
    func testSelfReferenceIsError() { XCTAssertEqual(errors(recipe(step("a", prompt: "{{a.output}}"))).first?.nodeID, "a") }
    func testLaterSiblingInLoopIsAllowed() {
        XCTAssertEqual(errors(recipe(loop("l", max: 2, step("a", prompt: "{{b.output}}"), step("b")))), [])
    }
    func testLaterNodeNestedInLoopIsAllowed() {
        XCTAssertEqual(errors(recipe(loop("l", max: 2, step("a", prompt: "{{b.verdict}}"), parallel("p", step("b"))))), [])
    }
    func testSiblingBranchReferenceIsError() {
        XCTAssertEqual(errors(recipe(parallel("p", step("a"), step("b", prompt: "{{a.output}}")))).first?.nodeID, "b")
    }
    func testReferenceAfterParallelIsAllowed() {
        XCTAssertTrue(errors(recipe(parallel("p", step("a"), step("b")), step("c", prompt: "{{a.output}} {{b.output}}"))).isEmpty)
    }
    func testPreviousOutputInFirstNodeIsError() {
        XCTAssertEqual(errors(recipe(step("a", prompt: "{{previous.output}}"))).first?.nodeID, "a")
        XCTAssertEqual(errors(recipe(step("x"), loop("l", max: 2, step("a", prompt: "{{previous.output}}")))).first?.nodeID, "a")
        XCTAssertEqual(errors(recipe(step("x"), .sequence(SequenceNode(id: "s", steps: [step("a", prompt: "{{previous.output}}")])))).first?.nodeID, "a")
        XCTAssertEqual(errors(recipe(step("x"), parallel("p", step("a", prompt: "{{previous.output}}"), step("b")))).first?.nodeID, "a")
    }
    func testPreviousOutputAfterSiblingIsAllowed() {
        XCTAssertTrue(errors(recipe(step("a"), step("b", prompt: "{{previous.output}}"))).isEmpty)
    }
    func testPreviousOutputAfterContainerOrApprovalIsError() {
        XCTAssertEqual(errors(recipe(loop("l", max: 2, step("a")), step("b", prompt: "{{previous.output}}"))).first?.nodeID, "b")
        XCTAssertEqual(errors(recipe(step("a", artifacts: ["x": "{{run.dir}}/x.md"]), approval("g", ["x"], revise: "a"),
                                     step("b", prompt: "{{previous.output}}"))).first?.nodeID, "b")
    }
    func testArtifactReferenceNeedsStrictlyEarlierDeclaration() {
        XCTAssertEqual(errors(recipe(loop("l", max: 2, step("a", prompt: "{{artifacts.d}}"), step("b", artifacts: ["d": "{{run.dir}}/d.md"])))).first?.nodeID, "a")
    }
    func testArtifactPathMayUseLoopReferences() {
        XCTAssertTrue(errors(recipe(loop("l", max: 2, step("a", artifacts: ["d": "{{run.dir}}/pass-{{loop.iteration}}.md"])))).isEmpty)
        XCTAssertEqual(errors(recipe(step("a", artifacts: ["d": "pass-{{loop.iteration}}.md"]))).first?.nodeID, "a")
    }
    func testWriteStepInParallelIsError() {
        XCTAssertEqual(errors(recipe(parallel("p", step("a", role: "coder")))).first?.nodeID, "a")
    }
    func testCommandInParallelIsError() {
        XCTAssertEqual(errors(recipe(parallel("p", command("c")))).first?.nodeID, "c")
    }
    func testReadOnlyStepWithTwoArtifacts() {
        XCTAssertEqual(errors(recipe(step("a", role: "planner", artifacts: ["x": "{{run.dir}}/x.md", "y": "{{run.dir}}/y.md"]))).first?.nodeID, "a")
        XCTAssertTrue(errors(recipe(step("a", role: "coder", artifacts: ["x": "x.md", "y": "y.md"]))).isEmpty)
    }
    func testReadOnlyArtifactMustBeUnderRunDir() {
        let e = RecipeValidator.validate(recipe(step("a", role: "planner", artifacts: ["plan": "docs/plan.md"])), role: builtInRole)
        XCTAssertEqual(e.map(\.message), ["Artifact \"plan\" of read-only step \"a\" must be under {{run.dir}}."])
        XCTAssertEqual(e.first?.nodeID, "a")
        XCTAssertEqual(e.first?.severity, .error)
        XCTAssertTrue(errors(recipe(step("a", role: "planner", artifacts: ["plan": "{{run.dir}}/plan.md"]))).isEmpty)
        XCTAssertTrue(errors(recipe(step("a", role: "coder", artifacts: ["code": "src/x.swift"]))).isEmpty,
                      "a write step writes its own artifacts anywhere")
    }
    func testArtifactNamesUnique() {
        let e = errors(recipe(step("a", artifacts: ["x": "{{run.dir}}/x.md"]), step("b", artifacts: ["x": "{{run.dir}}/y.md"])))
        XCTAssertEqual(e.first?.nodeID, "b")
    }
    func testApprovalArtifactsMustBeEarlier() {
        XCTAssertEqual(errors(recipe(approval("g", ["req"], revise: "a"), step("a", artifacts: ["req": "{{run.dir}}/r.md"]))).first?.nodeID, "g")
        XCTAssertTrue(errors(recipe(step("a", artifacts: ["req": "{{run.dir}}/r.md"]), approval("g", ["req"], revise: "a"))).isEmpty)
    }
    func testApprovalUnknownArtifact() {
        XCTAssertEqual(errors(recipe(step("a", artifacts: ["req": "{{run.dir}}/r.md"]), approval("g", ["nope"], revise: "a"))).first?.nodeID, "g")
    }
    func testReviseStepMustDeclareOneOfTheArtifacts() {
        let r = recipe(step("a", artifacts: ["req": "{{run.dir}}/r.md"]), step("b"), approval("g", ["req"], revise: "b"))
        XCTAssertEqual(errors(r).first?.nodeID, "g")
    }
    func testReviseStepMustBeAStep() {
        let r = recipe(step("a", artifacts: ["req": "{{run.dir}}/r.md"]), approval("g", ["req"], revise: "ghost"))
        XCTAssertEqual(errors(r).first?.nodeID, "g")
    }
    func testUnknownRole() {
        XCTAssertEqual(errors(recipe(step("a", role: "ghost"))).first?.nodeID, "a")
        XCTAssertEqual(errors(recipe(.review(ReviewNode(id: "r", role: "ghost")))).first?.nodeID, "r")
    }
    func testUnknownArtifactReference() {
        XCTAssertEqual(errors(recipe(step("a", prompt: "{{artifacts.nope}}"))).first?.nodeID, "a")
    }
    func testArtifactDeclaredLaterIsError() {
        XCTAssertEqual(errors(recipe(step("a", prompt: "{{artifacts.x}}"), step("b", artifacts: ["x": "{{run.dir}}/x.md"]))).first?.nodeID, "a")
    }
    func testArtifactPathMayOnlyUseRunAndInput() {
        XCTAssertEqual(errors(recipe(step("a"), step("b", artifacts: ["x": "{{a.output}}.md"]))).first?.nodeID, "b")
        XCTAssertTrue(errors(recipe(step("b", artifacts: ["x": "{{run.dir}}/x.md"]))).isEmpty)
    }
    func testCommandRunIsScanned() {
        XCTAssertEqual(errors(recipe(command("c", run: "echo {{ghost.output}}"))).first?.nodeID, "c")
    }
    func testRunAndLoopKeys() {
        XCTAssertEqual(errors(recipe(step("a", prompt: "{{run.nope}}"))).first?.nodeID, "a")
        XCTAssertEqual(errors(recipe(step("a", prompt: "{{loop.iteration}}"))).first?.nodeID, "a")
        XCTAssertEqual(errors(recipe(loop("l", max: 2, step("a", prompt: "{{loop.nope}}")))).first?.nodeID, "a")
        XCTAssertTrue(errors(recipe(step("a", prompt: "{{run.dir}} {{run.slug}} {{run.branch}} {{run.baseCommit}}"))).isEmpty)
    }

    func testVisibleReferencesAtNode() {
        let r = recipe(step("a", artifacts: ["req": "{{run.dir}}/r.md"]), loop("l", max: 2, step("b"), step("c")))
        let refs = RecipeValidator.visibleReferences(in: r, at: "b", role: builtInRole)
        XCTAssertTrue(refs.contains(.output("a"))); XCTAssertTrue(refs.contains(.output("c")))
        XCTAssertTrue(refs.contains(.artifact("req"))); XCTAssertTrue(refs.contains(.loop("iteration")))
        XCTAssertFalse(refs.contains(.output("b")))
        XCTAssertFalse(refs.contains(.previousOutput))
    }
    func testVisibleReferencesExcludeSiblingBranchAndLater() {
        let r = recipe([parallel("p", step("a"), step("b")), step("c")], inputs: ["task": WorkflowInput(kind: .string)])
        let refs = RecipeValidator.visibleReferences(in: r, at: "b", role: builtInRole)
        XCTAssertFalse(refs.contains(.output("a"))); XCTAssertFalse(refs.contains(.output("c")))
        XCTAssertTrue(refs.contains(.input("task"))); XCTAssertFalse(refs.contains(.loop("max")))
        let atC = RecipeValidator.visibleReferences(in: r, at: "c", role: builtInRole)
        XCTAssertTrue(atC.contains(.output("a"))); XCTAssertFalse(atC.contains(.previousOutput))
    }
}
