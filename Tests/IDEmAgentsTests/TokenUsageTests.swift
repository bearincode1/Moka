import XCTest
@testable import IDEmAgents

final class TokenUsageTests: XCTestCase {
    func testCumulativeSnapshotsBecomePerTurnCounts() {
        var tracker = TokenUsageTracker()
        tracker.beginTurn()
        XCTAssertEqual(tracker.apply(cumulative: TokenUsage(input: 1000, output: 100, cachedInput: 400)),
                       TokenUsage(input: 1000, output: 100, cachedInput: 400))
        XCTAssertEqual(tracker.apply(cumulative: TokenUsage(input: 1600, output: 180, cachedInput: 700)),
                       TokenUsage(input: 600, output: 80, cachedInput: 300))
        XCTAssertEqual(tracker.turn, TokenUsage(input: 1600, output: 180, cachedInput: 700))
        XCTAssertEqual(tracker.total, TokenUsage(input: 1600, output: 180, cachedInput: 700))

        tracker.beginTurn()
        XCTAssertEqual(tracker.turn, TokenUsage(), "a new turn starts empty")
        XCTAssertEqual(tracker.apply(cumulative: TokenUsage(input: 2000, output: 200, cachedInput: 800)),
                       TokenUsage(input: 400, output: 20, cachedInput: 100))
        XCTAssertEqual(tracker.turn, TokenUsage(input: 400, output: 20, cachedInput: 100))
        XCTAssertEqual(tracker.total, TokenUsage(input: 2000, output: 200, cachedInput: 800))
    }

    func testRepeatedSnapshotAddsNothing() {
        var tracker = TokenUsageTracker()
        let snapshot = TokenUsage(input: 900, output: 90, cachedInput: 300)
        tracker.apply(cumulative: snapshot)
        tracker.apply(cumulative: snapshot)
        tracker.apply(cumulative: snapshot)
        XCTAssertEqual(tracker.turn, snapshot)
        XCTAssertEqual(tracker.total, snapshot)
    }

    func testCountsThatDroppedBelongToTheTurnThatReportedThem() {
        var tracker = TokenUsageTracker(snapshot: TokenUsage(input: 5000, output: 500, cachedInput: 2000), total: TokenUsage(input: 5000, output: 500, cachedInput: 2000))
        tracker.beginTurn()
        // The agent restarted its counters: all of the new value is this turn's.
        XCTAssertEqual(tracker.apply(cumulative: TokenUsage(input: 300, output: 30, cachedInput: 100)),
                       TokenUsage(input: 300, output: 30, cachedInput: 100))
        XCTAssertEqual(tracker.total, TokenUsage(input: 5300, output: 530, cachedInput: 2100))
    }

    func testReplayedHistoryOnlyMovesTheBaseline() {
        var tracker = TokenUsageTracker(snapshot: TokenUsage(input: 1000, output: 100, cachedInput: 400))
        tracker.rebase(TokenUsage(input: 4000, output: 400, cachedInput: 1600))
        XCTAssertEqual(tracker.turn, TokenUsage())
        XCTAssertEqual(tracker.total, TokenUsage())
        XCTAssertEqual(tracker.apply(cumulative: TokenUsage(input: 4500, output: 450, cachedInput: 1800)),
                       TokenUsage(input: 500, output: 50, cachedInput: 200))
    }

    func testPerTurnCountsAreTakenAsTheyAre() {
        var tracker = TokenUsageTracker()
        tracker.beginTurn()
        tracker.apply(turn: TokenUsage(input: 120, output: 15, cachedInput: 80))
        tracker.beginTurn()
        tracker.apply(turn: TokenUsage(input: 60, output: 5, cachedInput: 20))
        XCTAssertEqual(tracker.turn, TokenUsage(input: 60, output: 5, cachedInput: 20))
        XCTAssertEqual(tracker.total, TokenUsage(input: 180, output: 20, cachedInput: 100))
    }

    func testUsageUpdateReportsContextCostAndCounts() throws {
        guard case .usage(let report) = SessionUpdate.parse([
            "sessionUpdate": "usage_update", "used": 53000, "size": 200000,
            "cost": ["amount": 0.045, "currency": "USD"],
        ]) else { return XCTFail("not a usage update") }
        XCTAssertEqual(report.context, ContextUsage(used: 53000, size: 200000))
        XCTAssertEqual(report.cost, 0.045)
        XCTAssertEqual(report.currency, "USD")
        XCTAssertNil(report.tokens, "context-window occupancy is not token counts")

        guard case .usage(let counted) = SessionUpdate.parse([
            "sessionUpdate": "usage_update", "used": 10, "size": 100,
            "tokens": ["inputTokens": 1000, "outputTokens": 200, "cachedInputTokens": 300],
        ]) else { return XCTFail("not a usage update") }
        XCTAssertEqual(counted.tokens, TokenUsage(input: 1000, output: 200, cachedInput: 300))

        guard case .usage(let flat) = SessionUpdate.parse([
            "sessionUpdate": "usage_update", "input_tokens": 7, "output_tokens": 3,
            "context_window": ["used": 20, "size": 40],
        ]) else { return XCTFail("not a usage update") }
        XCTAssertEqual(flat.tokens, TokenUsage(input: 7, output: 3, cachedInput: 0))
        XCTAssertEqual(flat.context, ContextUsage(used: 20, size: 40))
        XCTAssertNil(flat.cost)
    }

    func testCountsThatWouldOverflowSaturateInsteadOfTrapping() {
        let huge = TokenUsage(input: .max, output: .max, cachedInput: .max)
        XCTAssertEqual(huge + huge, huge, "a sum past Int.max saturates rather than trapping")
        XCTAssertEqual(huge.total, .max)

        var tracker = TokenUsageTracker(snapshot: huge)
        tracker.beginTurn()
        tracker.apply(turn: huge)
        tracker.apply(turn: huge)
        XCTAssertEqual(tracker.turn, huge)
        XCTAssertEqual(tracker.total, huge)
        // A snapshot that repeats one at the limit gains nothing rather than wrapping around.
        XCTAssertEqual(tracker.apply(cumulative: huge), TokenUsage())
    }

    func testReportedCountsThatAreNotUsableAreNotTaken() throws {
        // Counts an agent reports are trusted only when they are whole, non-negative and fit in Int.
        for bad in [Int.max, -5] as [Any] {
            guard case .usage(let report) = SessionUpdate.parse([
                "sessionUpdate": "usage_update", "used": 10, "size": 100,
                "tokens": ["inputTokens": bad, "outputTokens": 5],
            ]) else { return XCTFail("not a usage update") }
            XCTAssertNil(report.tokens, "\(bad) is not a usable input count")
        }
        guard case .usage(let fractional) = SessionUpdate.parse([
            "sessionUpdate": "usage_update", "used": 12.5, "size": 100,
        ]) else { return XCTFail("not a usage update") }
        XCTAssertNil(fractional.context, "12.5 is not a usable occupancy")
    }

    func testUsageSurvivesCoding() throws {
        let usage = TokenUsage(input: 12, output: 3, cachedInput: 4)
        let data = try JSONEncoder().encode(usage)
        XCTAssertEqual(try JSONDecoder().decode(TokenUsage.self, from: data), usage)
        let context = ContextUsage(used: 15, size: nil)
        XCTAssertEqual(try JSONDecoder().decode(ContextUsage.self, from: try JSONEncoder().encode(context)), context)
    }
}
