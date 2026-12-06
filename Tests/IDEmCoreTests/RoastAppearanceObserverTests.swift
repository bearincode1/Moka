import XCTest
import AppKit
@testable import IDEmCore

@MainActor
final class RoastAppearanceObserverTests: XCTestCase {
    func testFiresOnThemeChangeAndAppearanceChange() {
        var n = 0
        let o = RoastAppearanceObserver { n += 1 }
        NotificationCenter.default.post(name: ThemeRegistry.didChange, object: nil)
        XCTAssertEqual(n, 1)
        o.appearanceChanged()
        XCTAssertEqual(n, 2)
    }

    func testStopsFiringAfterRelease() {
        var n = 0
        var o: RoastAppearanceObserver? = RoastAppearanceObserver { n += 1 }
        XCTAssertNotNil(o)
        o = nil
        NotificationCenter.default.post(name: ThemeRegistry.didChange, object: nil)
        XCTAssertEqual(n, 0)
    }
}
