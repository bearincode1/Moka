import XCTest
@testable import IDEmWorkflows

final class RecipeEditingTests: XCTestCase {
    private func recipe(_ nodes: WorkflowNode...) -> WorkflowRecipe {
        WorkflowRecipe(version: 1, name: "t", description: nil, inputs: [:], steps: nodes)
    }
    private func step(_ id: String, prompt: String = "", artifacts: [String: String] = [:]) -> WorkflowNode {
        .step(StepNode(id: id, role: "coder", prompt: prompt, artifacts: artifacts))
    }
    private func loop(_ id: String, until: StopCondition? = nil, _ nodes: WorkflowNode...) -> WorkflowNode {
        .loop(RepeatNode(id: id, steps: nodes, maxIterations: 3, stopCondition: until))
    }
    private func parallel(_ id: String, _ nodes: WorkflowNode...) -> WorkflowNode {
        .parallel(ParallelNode(id: id, branches: nodes))
    }
    private func ids(_ r: WorkflowRecipe) -> [String] { r.steps.map(\.id) }

    // MARK: newNode

    func testNewNodeDefaults() {
        let r = recipe()
        guard case .step(let s) = RecipeEditing.newNode(.step, in: r) else { return XCTFail() }
        XCTAssertEqual(s.id, "step-1"); XCTAssertEqual(s.role, "coder")
        guard case .review(let v) = RecipeEditing.newNode(.review, in: r) else { return XCTFail() }
        XCTAssertEqual(v.id, "review-1"); XCTAssertEqual(v.role, "reviewer")
        guard case .command(let c) = RecipeEditing.newNode(.command, in: r) else { return XCTFail() }
        XCTAssertEqual(c.id, "command-1"); XCTAssertEqual(c.run, "")
        guard case .approval(let a) = RecipeEditing.newNode(.approval, in: r) else { return XCTFail() }
        XCTAssertEqual(a.id, "approval-1"); XCTAssertEqual(a.artifacts, [])
        guard case .loop(let l) = RecipeEditing.newNode(.loop, in: r) else { return XCTFail() }
        XCTAssertEqual(l.id, "loop-1"); XCTAssertEqual(l.maxIterations, 3); XCTAssertNil(l.stopCondition)
        guard case .parallel(let p) = RecipeEditing.newNode(.parallel, in: r) else { return XCTFail() }
        XCTAssertEqual(p.id, "parallel-1"); XCTAssertEqual(p.joinPolicy, .all)
    }

    func testNewNodeUsesSmallestFreeNumber() {
        let r = recipe(step("step-1"), loop("loop-1", step("step-3")))
        XCTAssertEqual(RecipeEditing.newNode(.step, in: r).id, "step-2")
        XCTAssertEqual(RecipeEditing.newNode(.loop, in: r).id, "loop-2")
    }

    // MARK: insert

    func testInsertAfterSiblingAndAppend() throws {
        var r = recipe(step("a"), step("c"))
        try RecipeEditing.insert(step("b"), after: "a", inside: nil, in: &r)
        XCTAssertEqual(ids(r), ["a", "b", "c"])
        try RecipeEditing.insert(step("d"), after: nil, inside: nil, in: &r)
        XCTAssertEqual(ids(r), ["a", "b", "c", "d"])
    }

    func testInsertInsideContainersAndParallelBranch() throws {
        var r = recipe(loop("l", step("a")), parallel("p", step("x")))
        try RecipeEditing.insert(step("b"), after: nil, inside: "l", in: &r)
        try RecipeEditing.insert(step("y"), after: nil, inside: "p", in: &r)
        XCTAssertEqual(r.steps[0].children.map(\.id), ["a", "b"])
        XCTAssertEqual(r.steps[1].children.map(\.id), ["x", "y"])
    }

    func testInsertInvalidCombosThrowAndLeaveUnchanged() {
        var r = recipe(step("a"), loop("l", step("b")))
        let before = r
        XCTAssertThrowsError(try RecipeEditing.insert(step("n"), after: nil, inside: "a", in: &r)) {
            XCTAssertEqual($0 as? RecipeEditError, .invalidTarget("a"))
        }
        XCTAssertThrowsError(try RecipeEditing.insert(step("n"), after: nil, inside: "zz", in: &r)) {
            XCTAssertEqual($0 as? RecipeEditError, .unknownID("zz"))
        }
        XCTAssertThrowsError(try RecipeEditing.insert(step("n"), after: "a", inside: "l", in: &r))
        XCTAssertThrowsError(try RecipeEditing.insert(step("a"), after: nil, inside: nil, in: &r)) {
            XCTAssertEqual($0 as? RecipeEditError, .duplicateID("a"))
        }
        XCTAssertThrowsError(try RecipeEditing.insert(step("Bad_Id"), after: nil, inside: nil, in: &r)) {
            guard case .invalidID("Bad_Id", _)? = $0 as? RecipeEditError else { return XCTFail() }
        }
        XCTAssertThrowsError(try RecipeEditing.insert(loop("m", step("q"), step("q")), after: nil, inside: nil, in: &r)) {
            XCTAssertEqual($0 as? RecipeEditError, .duplicateID("q"))
        }
        XCTAssertEqual(r, before)
    }

    // MARK: delete

    func testDeleteRemovesSubtreeAndIgnoresUnknown() {
        var r = recipe(step("a"), loop("l", step("b")))
        RecipeEditing.delete("l", in: &r)
        XCTAssertEqual(ids(r), ["a"])
        RecipeEditing.delete("nope", in: &r)
        XCTAssertEqual(ids(r), ["a"])
    }

    func testDeleteLeavesReferencesAlone() {
        var r = recipe(step("a"), step("b", prompt: "{{a.output}}"))
        RecipeEditing.delete("a", in: &r)
        XCTAssertEqual(r.node("b"), step("b", prompt: "{{a.output}}"))
    }

    // MARK: duplicate

    func testDuplicateGetsUniqueIDs() {
        var r = recipe(step("a"), step("z"))
        XCTAssertEqual(RecipeEditing.duplicate("a", in: &r), "a-copy")
        XCTAssertEqual(RecipeEditing.duplicate("a", in: &r), "a-copy-2")
        XCTAssertEqual(ids(r), ["a", "a-copy-2", "a-copy", "z"])
        XCTAssertNil(RecipeEditing.duplicate("nope", in: &r))
    }

    func testDuplicateRepointsInnerReferencesOnly() {
        var r = recipe(step("pre"), loop("l", until: .verdict(.approved, of: "b"),
                                         step("a", prompt: "{{pre.output}} {{steps.b.output}}"),
                                         step("b", prompt: "{{a.output}} {{a.verdict}}")))
        XCTAssertEqual(RecipeEditing.duplicate("l", in: &r), "l-copy")
        XCTAssertEqual(ids(r), ["pre", "l", "l-copy"])
        guard case .loop(let copy) = r.steps[2] else { return XCTFail() }
        XCTAssertEqual(copy.stopCondition, .verdict(.approved, of: "b-copy"))
        XCTAssertEqual(copy.steps.map(\.id), ["a-copy", "b-copy"])
        XCTAssertEqual(copy.steps[0], step("a-copy", prompt: "{{pre.output}} {{steps.b-copy.output}}"))
        XCTAssertEqual(copy.steps[1], step("b-copy", prompt: "{{a-copy.output}} {{a-copy.verdict}}"))
        XCTAssertEqual(r.node("b"), step("b", prompt: "{{a.output}} {{a.verdict}}"))
    }

    func testDuplicateInsideParallelMakesNewBranchAndInsideNestedParent() {
        var r = recipe(parallel("p", step("x"), step("y")), loop("l", loop("inner", step("a"))))
        XCTAssertEqual(RecipeEditing.duplicate("x", in: &r), "x-copy")
        XCTAssertEqual(r.steps[0].children.map(\.id), ["x", "x-copy", "y"])
        XCTAssertEqual(RecipeEditing.duplicate("a", in: &r), "a-copy")
        XCTAssertEqual(r.node("inner")?.children.map(\.id), ["a", "a-copy"])
    }

    // MARK: wrap / unwrap

    func testWrapTwoSiblingsInLoop() throws {
        var r = recipe(step("a"), step("b"), step("c"))
        let id = try RecipeEditing.wrap(["a", "b"], in: .loop, in: &r)
        XCTAssertEqual(id, "loop-1")
        XCTAssertEqual(ids(r), ["loop-1", "c"])
        guard case .loop(let l) = r.steps[0] else { return XCTFail() }
        XCTAssertEqual(l.steps.map(\.id), ["a", "b"]); XCTAssertEqual(l.maxIterations, 3)
    }

    func testWrapInParallelMakesBranches() throws {
        var r = recipe(step("a"), step("b"))
        let id = try RecipeEditing.wrap(["a", "b"], in: .parallel, in: &r)
        XCTAssertEqual(r.node(id)?.children.map(\.id), ["a", "b"])
    }

    func testWrapRejectsNonContiguousOrNonSiblingsAndBadKind() {
        var r = recipe(step("a"), step("b"), loop("l", step("c")))
        let before = r
        XCTAssertThrowsError(try RecipeEditing.wrap(["a", "l"], in: .loop, in: &r)) {
            XCTAssertEqual($0 as? RecipeEditError, .nonContiguousWrap)
        }
        XCTAssertThrowsError(try RecipeEditing.wrap(["a", "c"], in: .loop, in: &r))
        XCTAssertThrowsError(try RecipeEditing.wrap(["b", "a"], in: .loop, in: &r))
        XCTAssertThrowsError(try RecipeEditing.wrap([], in: .loop, in: &r))
        XCTAssertThrowsError(try RecipeEditing.wrap(["a"], in: .step, in: &r))
        XCTAssertEqual(r, before)
    }

    func testUnwrapKeepsChildrenInPlace() throws {
        var r = recipe(step("a"), loop("l", step("b"), step("c")), parallel("p", step("x"), step("y")))
        try RecipeEditing.unwrap("l", in: &r)
        XCTAssertEqual(ids(r), ["a", "b", "c", "p"])
        try RecipeEditing.unwrap("p", in: &r)
        XCTAssertEqual(ids(r), ["a", "b", "c", "x", "y"])
        let before = r
        XCTAssertThrowsError(try RecipeEditing.unwrap("a", in: &r)) {
            XCTAssertEqual($0 as? RecipeEditError, .notAContainer("a"))
        }
        XCTAssertThrowsError(try RecipeEditing.unwrap("nope", in: &r))
        XCTAssertEqual(r, before)
    }

    func testUnwrapLoopInsideParallelBranchMakesSeparateBranches() throws {
        var r = recipe(parallel("p", step("x"), loop("l", step("b"), step("c"))))
        try RecipeEditing.unwrap("l", in: &r)
        XCTAssertEqual(r.steps[0].children.map(\.id), ["x", "b", "c"])
    }

    // MARK: move

    func testMoveWithinSameParentAccountsForRemoval() throws {
        var r = recipe(step("a"), step("b"), step("c"))
        try RecipeEditing.move("a", toParent: nil, index: 2, in: &r)
        XCTAssertEqual(ids(r), ["b", "a", "c"])
        try RecipeEditing.move("c", toParent: nil, index: 0, in: &r)
        XCTAssertEqual(ids(r), ["c", "b", "a"])
        try RecipeEditing.move("c", toParent: nil, index: 99, in: &r)
        XCTAssertEqual(ids(r), ["b", "a", "c"])
    }

    func testMoveIntoOtherParent() throws {
        var r = recipe(step("a"), loop("l", step("b")))
        try RecipeEditing.move("a", toParent: "l", index: 0, in: &r)
        XCTAssertEqual(ids(r), ["l"])
        XCTAssertEqual(r.steps[0].children.map(\.id), ["a", "b"])
    }

    func testMoveIntoOwnDescendantThrows() {
        var r = recipe(loop("outer", loop("inner", step("a"))))
        let before = r
        XCTAssertThrowsError(try RecipeEditing.move("outer", toParent: "inner", index: 0, in: &r)) {
            XCTAssertEqual($0 as? RecipeEditError, .moveIntoOwnDescendant("outer"))
        }
        XCTAssertThrowsError(try RecipeEditing.move("outer", toParent: "outer", index: 0, in: &r))
        XCTAssertThrowsError(try RecipeEditing.move("outer", toParent: "a", index: 0, in: &r))
        XCTAssertEqual(r, before)
    }

    // MARK: rename

    func testRenameUpdatesReferences() throws {
        var r = recipe(step("a"),
                       loop("l", until: .containsText("ok", of: "a"),
                            step("s", prompt: "x {{a.output}} {{ a.verdict }} {{steps.a.output}}",
                                 artifacts: ["f": "{{run.dir}}/a.md"])),
                       .command(CommandNode(id: "c", run: "echo {{a.output}}")),
                       .approval(ApprovalNode(id: "ap", artifacts: [], reviseStep: "a")))
        try RecipeEditing.rename("a", to: "b", in: &r)
        XCTAssertEqual(r.steps[0].id, "b")
        XCTAssertEqual(r.node("s"), step("s", prompt: "x {{b.output}} {{ b.verdict }} {{steps.b.output}}",
                                         artifacts: ["f": "{{run.dir}}/a.md"]))
        guard case .loop(let l) = r.steps[1] else { return XCTFail() }
        XCTAssertEqual(l.stopCondition, .containsText("ok", of: "b"))
        guard case .command(let c) = r.steps[2] else { return XCTFail() }
        XCTAssertEqual(c.run, "echo {{b.output}}")
        guard case .approval(let ap) = r.steps[3] else { return XCTFail() }
        XCTAssertEqual(ap.reviseStep, "b")
    }

    func testRenameIsPrefixSafeAndIgnoresPlainText() throws {
        var r = recipe(step("a"), step("ab"), step("s", prompt: "{{a.output}} {{ab.output}} a.output a says {{ab.verdict}}"))
        try RecipeEditing.rename("a", to: "z", in: &r)
        XCTAssertEqual(r.node("s"), step("s", prompt: "{{z.output}} {{ab.output}} a.output a says {{ab.verdict}}"))
    }

    func testRenameValidatesAndLeavesUnchanged() {
        var r = recipe(step("a"), step("b", prompt: "{{a.output}}"))
        let before = r
        XCTAssertThrowsError(try RecipeEditing.rename("a", to: "b", in: &r)) {
            XCTAssertEqual($0 as? RecipeEditError, .duplicateID("b"))
        }
        XCTAssertThrowsError(try RecipeEditing.rename("a", to: "Bad_Id", in: &r)) {
            guard case .invalidID("Bad_Id", _)? = $0 as? RecipeEditError else { return XCTFail() }
        }
        XCTAssertThrowsError(try RecipeEditing.rename("a", to: "loop", in: &r))
        XCTAssertThrowsError(try RecipeEditing.rename("nope", to: "q", in: &r)) {
            XCTAssertEqual($0 as? RecipeEditError, .unknownID("nope"))
        }
        XCTAssertEqual(r, before)
    }

    // MARK: replace

    func testReplaceSwapsNodeWithSameID() {
        var r = recipe(loop("l", step("a")))
        RecipeEditing.replace(step("a", prompt: "new"), in: &r)
        XCTAssertEqual(r.node("a"), step("a", prompt: "new"))
        let before = r
        RecipeEditing.replace(step("nope"), in: &r)
        XCTAssertEqual(r, before)
    }
}
