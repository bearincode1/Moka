import XCTest
@testable import MokaWorkflows

func mapLoop(_ id: String, max: Int = 3, _ kids: WorkflowNode...) -> WorkflowNode {
    .loop(RepeatNode(id: id, steps: kids, maxIterations: max))
}

func mapPar(_ id: String, _ kids: WorkflowNode...) -> WorkflowNode {
    .parallel(ParallelNode(id: id, branches: kids))
}

func mapGate(_ id: String, revise: String = "a") -> WorkflowNode {
    .approval(ApprovalNode(id: id, artifacts: [], reviseStep: revise))
}

final class RecipeMapLayoutTests: XCTestCase {
    private func layout(_ nodes: [WorkflowNode], width: CGFloat = 1000) -> RecipeMapLayout {
        RecipeMapLayout.make(nodes, width: width) { _ in CGSize(width: 100, height: 40) }
    }

    private func frame(_ l: RecipeMapLayout, _ id: String) -> CGRect { l.block(id)?.frame ?? .null }

    func testSequenceIsOneRowWithConnectors() {
        let l = layout([step("a"), step("b"), step("c")])
        XCTAssertEqual(l.blocks.map(\.frame.minX), [0, 116, 232])
        XCTAssertEqual(Set(l.blocks.map(\.frame.minY)), [0])
        XCTAssertEqual(l.lines.count, 2)
        XCTAssertEqual(l.lines.first, .init(from: CGPoint(x: 100, y: 20), to: CGPoint(x: 116, y: 20)))
        XCTAssertEqual(l.size, CGSize(width: 332, height: 40))
    }

    func testLoopInsideLoop() {
        let l = layout([mapLoop("outer", mapLoop("inner", step("a")), step("b"))])
        XCTAssertEqual(l.blocks.map(\.id), ["outer", "inner", "a", "b"])
        XCTAssertEqual(l.blocks.map(\.depth), [0, 1, 2, 1])
        XCTAssertTrue(frame(l, "outer").contains(frame(l, "inner")))
        XCTAssertTrue(frame(l, "inner").contains(frame(l, "a")))
        XCTAssertTrue(frame(l, "outer").contains(frame(l, "b")))
        XCTAssertFalse(frame(l, "inner").intersects(frame(l, "b")))
        XCTAssertEqual(l.block("outer")?.kind, .loop)
    }

    func testParallelInsideLoop() {
        let l = layout([mapLoop("loop", mapPar("par", step("a"), step("b")))])
        XCTAssertEqual(frame(l, "a").minX, frame(l, "b").minX)
        XCTAssertEqual(frame(l, "b").minY - frame(l, "a").maxY, 6)
        XCTAssertTrue(frame(l, "loop").contains(frame(l, "par")))
        XCTAssertTrue(frame(l, "par").contains(frame(l, "a")))
        XCTAssertTrue(frame(l, "par").contains(frame(l, "b")))
        XCTAssertEqual(l.block("par")?.kind, .parallel)
        // A line down each side, and a tick each side per branch.
        XCTAssertEqual(l.lines.count, 6)
        XCTAssertEqual(l.lines.filter { $0.from.x == $0.to.x }.count, 2)
    }

    func testGateKind() {
        let review = WorkflowNode.review(ReviewNode(id: "r", role: "reviewer"))
        let command = WorkflowNode.command(CommandNode(id: "c", run: "true"))
        let l = layout([step("a"), mapGate("g"), review, command])
        XCTAssertEqual(l.blocks.map(\.kind), [.leaf, .gate, .leaf, .leaf])
    }

    func testEmptyRecipe() {
        let l = layout([])
        XCTAssertTrue(l.blocks.isEmpty)
        XCTAssertTrue(l.lines.isEmpty)
        XCTAssertEqual(l.size, .zero)
    }

    func testEmptyLoopHasPlaceholderSize() {
        let l = layout([mapLoop("loop")])
        XCTAssertEqual(frame(l, "loop").size, CGSize(width: 84, height: 74))
    }

    func testFiftyStepsWrapAtNarrowWidth() {
        let l = layout((1...50).map { step("s\($0)") }, width: 360)
        XCTAssertEqual(l.blocks.count, 50)
        XCTAssertTrue(l.blocks.allSatisfy { $0.frame.maxX <= 360 && $0.frame.minX >= 0 })
        XCTAssertLessThanOrEqual(l.size.width, 360)
        for (i, a) in l.blocks.enumerated() {
            for b in l.blocks[(i + 1)...] { XCTAssertFalse(a.frame.intersects(b.frame), "\(a.id) over \(b.id)") }
        }
        // Reading order: down the rows, then along each row.
        for (a, b) in zip(l.blocks, l.blocks.dropFirst()) {
            XCTAssertTrue(b.frame.minY > a.frame.minY || (b.frame.minY == a.frame.minY && b.frame.minX > a.frame.minX))
        }
        XCTAssertGreaterThan(Set(l.blocks.map(\.frame.minY)).count, 10)
        XCTAssertTrue(l.blocks.allSatisfy { $0.frame.maxY <= l.size.height })
    }

    func testGroupMovesWholeToNextRow() {
        let l = layout([step("a"), mapLoop("loop", step("b"), step("c"))], width: 300)
        XCTAssertGreaterThanOrEqual(frame(l, "loop").minY, frame(l, "a").maxY)
        XCTAssertEqual(frame(l, "b").minY, frame(l, "c").minY)
        XCTAssertLessThanOrEqual(frame(l, "loop").maxX, 300)
    }

    func testGroupWiderThanRowWrapsInside() {
        let l = layout([mapLoop("loop", step("a"), step("b"), step("c"), step("d"), step("e"))], width: 300)
        XCTAssertGreaterThan(Set(["a", "b", "c", "d", "e"].map { frame(l, $0).minY }).count, 1)
        XCTAssertLessThanOrEqual(frame(l, "loop").maxX, 300)
        for id in ["a", "b", "c", "d", "e"] { XCTAssertTrue(frame(l, "loop").contains(frame(l, id))) }
    }

    func testWidthSmallerThanABox() {
        let l = layout([step("a"), step("b"), step("c")], width: 50)
        XCTAssertEqual(l.blocks.count, 3)
        XCTAssertEqual(Set(l.blocks.map(\.frame.minY)).count, 3)
    }

    func testSequenceInParallelBranchIsARow() {
        let seq = WorkflowNode.sequence(SequenceNode(id: "seq", steps: [step("a"), step("b")]))
        let l = layout([mapPar("par", seq, step("c"))])
        XCTAssertEqual(l.blocks.map(\.id), ["par", "seq", "a", "b", "c"])
        XCTAssertEqual(frame(l, "a").minY, frame(l, "b").minY)
        XCTAssertEqual(frame(l, "seq"), frame(l, "a").union(frame(l, "b")))
        XCTAssertGreaterThan(frame(l, "c").minY, frame(l, "a").maxY)
    }

    func testBlockAtPointPicksInnermost() {
        let l = layout([mapLoop("loop", step("a"))])
        let a = frame(l, "a")
        XCTAssertEqual(l.block(at: CGPoint(x: a.midX, y: a.midY))?.id, "a")
        XCTAssertEqual(l.block(at: CGPoint(x: 4, y: 4))?.id, "loop")
        XCTAssertNil(l.block(at: CGPoint(x: 900, y: 900)))
    }
}

extension RecipeMapLayoutTests {
    func testLoopIsWideEnoughForItsCornerText() {
        let l = RecipeMapLayout.make([mapLoop("loop", step("a"))], width: 1000, header: { _ in 180 }) { _ in CGSize(width: 100, height: 40) }
        XCTAssertEqual(l.block("loop")?.frame.width, 200)
        let narrow = RecipeMapLayout.make([mapLoop("loop", step("a"))], width: 150, header: { _ in 180 }) { _ in CGSize(width: 100, height: 40) }
        XCTAssertEqual(narrow.block("loop")?.frame.width, 150)
    }
}
