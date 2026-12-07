import XCTest
@testable import MokaCore

final class MokaArtworkTests: XCTestCase {
    func testVariantThresholds() {
        XCTAssertEqual(MokaLoadingVariant.forSide(12), .cup)
        XCTAssertEqual(MokaLoadingVariant.forSide(23.9), .cup)
        XCTAssertEqual(MokaLoadingVariant.forSide(24), .pot)
        XCTAssertEqual(MokaLoadingVariant.forSide(47.9), .pot)
        XCTAssertEqual(MokaLoadingVariant.forSide(48), .pour)
        XCTAssertEqual(MokaLoadingVariant.forSide(0), .cup)
    }

    func testLoopDurations() {
        XCTAssertEqual(MokaLoadingVariant.cup.loopDuration, 3.6)
        XCTAssertEqual(MokaLoadingVariant.pot.loopDuration, 1.5)
        XCTAssertEqual(MokaLoadingVariant.pour.loopDuration, 4)
    }

    func testEveryPathFitsTheUnitSquare() {
        let square = CGRect(x: 0, y: 0, width: MokaArtwork.unit, height: MokaArtwork.unit)
        let all = [MokaArtwork.potLower, MokaArtwork.potUpper, MokaArtwork.lid, MokaArtwork.handle, MokaArtwork.stream,
                   MokaArtwork.rivulet, MokaArtwork.looseDrop, MokaArtwork.cupBody, MokaArtwork.cupHandle, MokaArtwork.cupStream] + MokaArtwork.steam
        for path in all { XCTAssertTrue(square.contains(path.boundingBoxOfPath)) }
    }

    func testCupStreamFallsFromTheTopIntoTheCup() {
        let stream = MokaArtwork.cupStream.boundingBoxOfPath, cup = MokaArtwork.cupBody.boundingBoxOfPath
        XCTAssertEqual(stream.minY, 0, "the stream enters at the top edge")
        XCTAssertLessThan(stream.minY, cup.minY - 40, "with room above the rim to be seen falling")
        XCTAssertTrue(MokaArtwork.cupBody.contains(CGPoint(x: stream.midX, y: stream.maxY - 1)), "and ends inside the cup")
        // The outline is stroked: half its width must still fit the square on every side.
        let half = MokaArtwork.cupLineWidth / 2
        let drawn = cup.union(MokaArtwork.cupHandle.boundingBoxOfPath).insetBy(dx: -half, dy: -half)
        XCTAssertTrue(CGRect(x: 0, y: 0, width: MokaArtwork.unit, height: MokaArtwork.unit).contains(drawn))
    }

    func testStreamStartsBehindTheSpout() {
        // The stream's rightmost point sits inside the spout, so the pot drawn on top hides its start.
        XCTAssertTrue(MokaArtwork.potUpper.contains(CGPoint(x: MokaArtwork.stream.boundingBoxOfPath.maxX - 0.5, y: 58)))
    }
}
