import XCTest
@testable import IDEmCore

final class MokaArtworkTests: XCTestCase {
    func testVariantThresholds() {
        XCTAssertEqual(MokaLoadingVariant.forSide(12), .drop)
        XCTAssertEqual(MokaLoadingVariant.forSide(23.9), .drop)
        XCTAssertEqual(MokaLoadingVariant.forSide(24), .pot)
        XCTAssertEqual(MokaLoadingVariant.forSide(47.9), .pot)
        XCTAssertEqual(MokaLoadingVariant.forSide(48), .pour)
        XCTAssertEqual(MokaLoadingVariant.forSide(0), .drop)
    }

    func testLoopDurations() {
        XCTAssertEqual(MokaLoadingVariant.drop.loopDuration, 1.2)
        XCTAssertEqual(MokaLoadingVariant.pot.loopDuration, 1.5)
        XCTAssertEqual(MokaLoadingVariant.pour.loopDuration, 4)
    }

    func testEveryPathFitsTheUnitSquare() {
        let square = CGRect(x: 0, y: 0, width: MokaArtwork.unit, height: MokaArtwork.unit)
        let all = [MokaArtwork.potLower, MokaArtwork.potUpper, MokaArtwork.lid, MokaArtwork.handle, MokaArtwork.stream,
                   MokaArtwork.rivulet, MokaArtwork.looseDrop, MokaArtwork.fallingDrop, MokaArtwork.pool] + MokaArtwork.steam
        for path in all { XCTAssertTrue(square.contains(path.boundingBoxOfPath)) }
    }

    func testStreamStartsBehindTheSpout() {
        // The stream's rightmost point sits inside the spout, so the pot drawn on top hides its start.
        XCTAssertTrue(MokaArtwork.potUpper.contains(CGPoint(x: MokaArtwork.stream.boundingBoxOfPath.maxX - 0.5, y: 58)))
    }
}
