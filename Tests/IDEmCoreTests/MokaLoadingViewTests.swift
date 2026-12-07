import XCTest
import AppKit
@testable import IDEmCore

@MainActor final class MokaLoadingViewTests: XCTestCase {
    private func make(side: CGFloat, reduceMotion: Bool = false) -> (MokaLoadingView, NSWindow) {
        let view = MokaLoadingView(reduceMotion: { reduceMotion })
        view.frame = NSRect(x: 0, y: 0, width: side, height: side)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [], backing: .buffered, defer: true)
        window.contentView?.addSubview(view)
        view.layoutSubtreeIfNeeded()
        return (view, window)
    }

    func testHiddenUntilStartedAndAgainWhenStopped() {
        let (view, _) = make(side: 14)
        XCTAssertFalse(view.isShowing); XCTAssertFalse(view.isHidden)
        view.startAnimation(nil)
        XCTAssertTrue(view.isShowing); XCTAssertTrue(view.isAnimating); XCTAssertGreaterThan(view.animatedLayerCount, 0)
        view.stopAnimation(nil)
        XCTAssertFalse(view.isShowing); XCTAssertFalse(view.isHidden); XCTAssertFalse(view.isAnimating); XCTAssertEqual(view.animatedLayerCount, 0)
    }

    func testStaysVisibleWhenAskedTo() {
        let (view, _) = make(side: 14); view.isDisplayedWhenStopped = true
        view.stopAnimation(nil)
        XCTAssertTrue(view.isShowing)
    }

    func testVariantFollowsSize() {
        XCTAssertEqual(make(side: 14).0.variant, .cup)
        XCTAssertEqual(make(side: 32).0.variant, .pot)
        XCTAssertEqual(make(side: 64).0.variant, .pour)
    }

    func testEveryVariantAnimates() {
        for side in [14, 32, 64] as [CGFloat] {
            let (view, _) = make(side: side); view.startAnimation(nil)
            XCTAssertGreaterThan(view.animatedLayerCount, 0, "side \(side)")
        }
    }

    func testCupFillsWhileRunningAndRestsFullWithNoStream() {
        let (still, _) = make(side: 14, reduceMotion: true)
        still.startAnimation(nil)
        XCTAssertEqual(still.cupStreamRestHeight, 0, "no stream in the still drawing")
        XCTAssertEqual(still.cupCoffeeRestOffset, 0, "and the cup is full")
        XCTAssertEqual(still.animatedLayerCount, 0)
        let (running, _) = make(side: 14)
        running.startAnimation(nil)
        XCTAssertEqual(Set(running.cupAnimationKeys), ["stream.grow", "stream.retract", "coffee.rise", "coffee.fade"])
        RoastTestTheme.with(dark: true, roast: false) {
            let (dark, _) = make(side: 14)
            XCTAssertEqual(dark.coffeeColor.flatMap { NSColor(cgColor: $0)?.usingColorSpace(.sRGB) }, ChromeTheme.hex(0xC98A4B).usingColorSpace(.sRGB))
        }
    }

    func testReduceMotionShowsStillDrawing() {
        let (view, _) = make(side: 32, reduceMotion: true)
        view.startAnimation(nil)
        XCTAssertTrue(view.isShowing); XCTAssertTrue(view.isAnimating); XCTAssertEqual(view.animatedLayerCount, 0)
    }

    func testResizeAcrossThresholdSwitchesVariantAndKeepsAnimating() {
        let (view, _) = make(side: 20); view.startAnimation(nil)
        view.setFrameSize(NSSize(width: 30, height: 30)); view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.variant, .pot); XCTAssertGreaterThan(view.animatedLayerCount, 0)
    }

    func testStartTwiceAndStopWithoutStartAreHarmless() {
        let (view, _) = make(side: 14)
        view.stopAnimation(nil)
        view.startAnimation(nil); let once = view.animatedLayerCount
        view.startAnimation(nil)
        XCTAssertEqual(view.animatedLayerCount, once)
    }

    func testZeroSizeDoesNotCrash() {
        let (view, _) = make(side: 0)
        view.startAnimation(nil)
        XCTAssertEqual(view.animatedLayerCount, 0)
    }

    func testLeavingAndRejoiningAWindowResumes() {
        let (view, window) = make(side: 14); view.startAnimation(nil)
        view.removeFromSuperview()
        XCTAssertEqual(view.animatedLayerCount, 0); XCTAssertTrue(view.isAnimating)
        window.contentView?.addSubview(view); view.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(view.animatedLayerCount, 0)
    }

    func testColoursFollowTheTheme() {
        var light: (CGColor?, CGColor?) = (nil, nil), dark: (CGColor?, CGColor?) = (nil, nil)
        RoastTestTheme.with(dark: false, roast: false) { let v = make(side: 64).0; v.startAnimation(nil); light = (v.potColor, v.coffeeColor) }
        RoastTestTheme.with(dark: true, roast: false) { let v = make(side: 64).0; v.startAnimation(nil); dark = (v.potColor, v.coffeeColor) }
        XCTAssertNotNil(light.0); XCTAssertNotNil(light.1)
        XCTAssertNotEqual(light.0, dark.0)
    }

    func testAppearanceChangeRecolours() {
        RoastTestTheme.with(dark: false, roast: false) {
            let (view, _) = make(side: 32); view.startAnimation(nil)
            let before = view.potColor
            view.appearance = NSAppearance(named: .darkAqua)
            XCTAssertNotEqual(view.potColor, before)
        }
    }

    func testSitsOnTheTextLineInABaselineStack() {
        let (view, _) = make(side: 12)
        XCTAssertEqual(view.firstBaselineOffsetFromTop, 10)
        XCTAssertEqual(view.lastBaselineOffsetFromBottom, 2)
    }

    func testOnlyAVisibleIndicatorIsAnAccessibilityElement() {
        let (view, _) = make(side: 14)
        XCTAssertFalse(view.isAccessibilityElement())
        view.startAnimation(nil)
        XCTAssertTrue(view.isAccessibilityElement())
        view.stopAnimation(nil)
        XCTAssertFalse(view.isAccessibilityElement())
    }

    func testReduceMotionSwitchedWhileRunningIsHonoured() {
        var reduce = false
        let view = MokaLoadingView(reduceMotion: { reduce })
        view.frame = NSRect(x: 0, y: 0, width: 14, height: 14)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [], backing: .buffered, defer: true)
        window.contentView?.addSubview(view)
        view.startAnimation(nil)
        XCTAssertGreaterThan(view.animatedLayerCount, 0)
        let center = NSWorkspace.shared.notificationCenter
        reduce = true
        center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        XCTAssertEqual(view.animatedLayerCount, 0)
        reduce = false
        center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        XCTAssertGreaterThan(view.animatedLayerCount, 0)
    }

    func testHidingAnAncestorStopsTheAnimationAndShowingItResumes() {
        let (view, window) = make(side: 14)
        let panel = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        window.contentView?.addSubview(panel)
        panel.addSubview(view)
        view.startAnimation(nil)
        XCTAssertGreaterThan(view.animatedLayerCount, 0)
        panel.isHidden = true
        XCTAssertEqual(view.animatedLayerCount, 0); XCTAssertTrue(view.isAnimating)
        panel.isHidden = false
        XCTAssertGreaterThan(view.animatedLayerCount, 0)
    }

    func testStillSnapshots() {
        for (side, name) in [(14, "cup"), (32, "pot"), (64, "pour")] as [(CGFloat, String)] {
            for dark in [false, true] {
                RoastTestTheme.with(dark: dark, roast: false) {
                    let view = MokaLoadingView(reduceMotion: { true })
                    view.startAnimation(nil)
                    ViewSnapshot.write(view, size: NSSize(width: side, height: side), dark: dark, name: "moka-\(name)-\(dark ? "dark" : "light")")
                }
            }
        }
    }
}
