import AppKit
import QuartzCore

/// The app's indeterminate loading indicator: a coffee drawing that changes with the view's size (a cup filling, the
/// pot heating, or the pot pouring). It answers the same start/stop calls as `NSProgressIndicator`. The pot takes the
/// theme's secondary text colour; the coffee is brown on light chrome and caramel on dark. With Reduce Motion on it shows the still drawing.
/// It has no intrinsic size: give it width and height constraints.
@MainActor public final class MokaLoadingView: NSView {
    private let reduceMotion: () -> Bool
    private let art = CALayer()
    private var potLayers: [CAShapeLayer] = []      // filled with the pot colour
    private var steamLayers: [CAShapeLayer] = []    // stroked with the pot colour
    private var coffeeLayers: [CAShapeLayer] = []   // filled with the coffee colour
    private var builtVariant: MokaLoadingVariant?
    private var observer: RoastAppearanceObserver?

    private static let potTint = UI.dynamic { $0.secondaryText }
    /// Coffee brown on light chrome, caramel on dark: a theme's accent is often blue, which reads as water.
    private static let coffeeTint = UI.dynamic { $0.isDark ? ChromeTheme.hex(0xC98A4B) : ChromeTheme.hex(0x6B4226) }

    public var isDisplayedWhenStopped = false { didSet { syncHidden() } }
    public private(set) var isAnimating = false
    /// False while stopped with `isDisplayedWhenStopped` off.
    public var isShowing: Bool { alphaValue > 0 }
    public private(set) var variant: MokaLoadingVariant = .cup

    public init(reduceMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }) {
        self.reduceMotion = reduceMotion
        super.init(frame: .zero)
        wantsLayer = true
        art.bounds = CGRect(x: 0, y: 0, width: MokaArtwork.unit, height: MokaArtwork.unit)
        layer?.addSublayer(art)
        alphaValue = 0
        setAccessibilityElement(false)
        setAccessibilityRole(.progressIndicator)
        setAccessibilityLabel("Loading")
        observer = RoastAppearanceObserver { [weak self] in self?.recolour() }
        // Reduce Motion can be switched while the app runs. The centre drops this observer when the view goes away.
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(displayOptionsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    public override var isFlipped: Bool { true }

    @objc private func displayOptionsChanged() { refresh() }

    // In a first-baseline stack a plain view's top edge sits on the text baseline; like the system spinner, sit on the
    // line instead, with the bottom of the drawing just under the baseline.
    public override var firstBaselineOffsetFromTop: CGFloat { max(0, bounds.height - 2) }
    public override var lastBaselineOffsetFromBottom: CGFloat { min(2, bounds.height) }

    public func startAnimation(_ sender: Any?) {
        isAnimating = true
        syncHidden()
        refresh()
    }

    public func stopAnimation(_ sender: Any?) {
        isAnimating = false
        removeAnimations()
        syncHidden()
    }

    // MARK: Test hooks

    var animatedLayerCount: Int { allLayers.filter { !($0.animationKeys() ?? []).isEmpty }.count }
    var potColor: CGColor? { potLayers.first?.fillColor }
    var coffeeColor: CGColor? { coffeeLayers.first?.fillColor }
    /// The cup's stream is hidden at rest (its mask has no height) and its coffee sits at the top (no offset).
    var cupStreamRestHeight: CGFloat? { cupStreamMask?.bounds.height }
    var cupCoffeeRestOffset: CGFloat? { cupCoffee.map { $0.position.y - art.bounds.midY } }
    var cupAnimationKeys: [String] {
        (cupStreamMask?.animationKeys() ?? []).map { "stream." + $0 } + (cupCoffee?.animationKeys() ?? []).map { "coffee." + $0 }
    }

    // MARK: Layout

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        refresh()
    }

    public override func layout() {
        super.layout()
        refresh()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { removeAnimations() } else { refresh() }
    }

    // Also reached when an ancestor is hidden or shown: a collapsed panel should not keep animating.
    public override func viewDidHide() {
        super.viewDidHide()
        removeAnimations()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        refresh()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        observer?.appearanceChanged()
    }

    /// Like `NSProgressIndicator`, a stopped indicator turns invisible but keeps its place in the layout, so a stack
    /// view does not shift when loading starts. `isHidden` stays the owner's to set.
    private func syncHidden() {
        let showing = isAnimating || isDisplayedWhenStopped
        alphaValue = showing ? 1 : 0
        setAccessibilityElement(showing)   // an invisible indicator must not be read out as "Loading"
    }

    /// Brings the layers in line with the size and the running state. Safe to call at any time.
    private func refresh() {
        let side = min(bounds.width, bounds.height)
        variant = MokaLoadingVariant.forSide(side)
        guard side > 0 else { clear(); return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        art.position = CGPoint(x: bounds.midX, y: bounds.midY)
        art.setAffineTransform(CGAffineTransform(scaleX: side / MokaArtwork.unit, y: side / MokaArtwork.unit))
        if builtVariant != variant { build(variant) }
        CATransaction.commit()
        let shouldAnimate = isAnimating && window != nil && !isHiddenOrHasHiddenAncestor && !reduceMotion()
        if shouldAnimate {
            if animatedLayerCount == 0 { addAnimations(variant) }
        } else {
            removeAnimations()
        }
    }

    private func clear() {
        art.sublayers?.forEach { $0.removeFromSuperlayer() }
        potLayers = []; steamLayers = []; coffeeLayers = []
        builtVariant = nil
        lid = nil; wisps = []; pour = nil; pourMask = nil; looseDrop = nil; cupStreamMask = nil; cupCoffee = nil
    }

    // MARK: Drawing

    private var lid: CAShapeLayer?
    private var wisps: [CAShapeLayer] = []
    private var pour: CALayer?
    private var pourMask: CALayer?
    private var looseDrop: CAShapeLayer?
    private var cupStreamMask: CALayer?
    private var cupCoffee: CAShapeLayer?

    private var allLayers: [CALayer] {
        var found: [CALayer] = []
        func walk(_ layer: CALayer) {
            found.append(layer)
            if let mask = layer.mask { found.append(mask) }
            layer.sublayers?.forEach(walk)
        }
        walk(art)
        return found
    }

    /// A shape layer covering the whole artwork square, so paths keep the artwork's coordinates.
    private func shape(_ path: CGPath, anchor: CGPoint? = nil) -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.bounds = art.bounds
        if let anchor {
            layer.anchorPoint = CGPoint(x: anchor.x / MokaArtwork.unit, y: anchor.y / MokaArtwork.unit)
            layer.position = anchor
        } else {
            layer.position = CGPoint(x: art.bounds.midX, y: art.bounds.midY)
        }
        layer.path = path
        return layer
    }

    private func build(_ variant: MokaLoadingVariant) {
        clear()
        builtVariant = variant
        switch variant {
        case .cup:
            // Back to front: the stream, the coffee clipped to the cup, the outline. At rest the stream's mask has
            // no height and the coffee is at the top, so the still drawing is a full cup.
            let stream = shape(MokaArtwork.cupStream)
            let streamMask = CALayer()
            streamMask.backgroundColor = NSColor.black.cgColor
            streamMask.anchorPoint = .zero
            streamMask.position = .zero
            streamMask.bounds = CGRect(x: 0, y: 0, width: MokaArtwork.unit, height: 0)
            stream.mask = streamMask
            let inside = CALayer()
            inside.bounds = art.bounds
            inside.position = CGPoint(x: art.bounds.midX, y: art.bounds.midY)
            let clip = shape(MokaArtwork.cupBody)
            clip.fillColor = NSColor.black.cgColor
            inside.mask = clip
            let coffee = shape(MokaArtwork.cupCoffee)
            inside.addSublayer(coffee)
            coffeeLayers = [coffee, stream]
            cupStreamMask = streamMask; cupCoffee = coffee
            art.addSublayer(stream); art.addSublayer(inside)
            for path in [MokaArtwork.cupBody, MokaArtwork.cupHandle] {
                let line = shape(path)
                line.lineWidth = MokaArtwork.cupLineWidth
                line.lineCap = .round; line.lineJoin = .round
                steamLayers.append(line)   // stroked with the pot colour
                art.addSublayer(line)
            }
        case .pot:
            // The pot sits right of centre in the logo to leave room for the pour; here it stands alone, centred,
            // and lower to leave room for the steam.
            let group = CALayer()
            group.bounds = art.bounds
            group.position = CGPoint(x: art.bounds.midX - 24, y: art.bounds.midY + 14)
            art.addSublayer(group)
            for path in MokaArtwork.steam {
                let wisp = shape(path)
                wisp.fillColor = nil
                wisp.lineWidth = MokaArtwork.steamWidth * 1.5
                wisp.lineCap = .round
                steamLayers.append(wisp); wisps.append(wisp)
                group.addSublayer(wisp)
            }
            addPot(to: group)
        case .pour:
            let pour = CALayer()
            pour.bounds = art.bounds
            pour.position = CGPoint(x: art.bounds.midX, y: art.bounds.midY)
            let stream = shape(MokaArtwork.stream), rivulet = shape(MokaArtwork.rivulet)
            pour.addSublayer(stream); pour.addSublayer(rivulet)
            let mask = CALayer()
            mask.backgroundColor = NSColor.black.cgColor
            mask.anchorPoint = .zero
            mask.position = CGPoint(x: 0, y: 50)
            mask.bounds = CGRect(x: 0, y: 0, width: 92, height: 112)
            pour.mask = mask
            let drop = shape(MokaArtwork.looseDrop)
            coffeeLayers = [stream, rivulet, drop]
            self.pour = pour; pourMask = mask; looseDrop = drop
            art.addSublayer(pour); art.addSublayer(drop)
            addPot(to: art)
        }
        recolour()
    }

    private func addPot(to parent: CALayer) {
        let lower = shape(MokaArtwork.potLower)
        let upper = shape(MokaArtwork.potUpper)
        upper.opacity = 0.75   // the logo's second cream tone, with one theme colour
        let lid = shape(MokaArtwork.lid, anchor: MokaArtwork.lidPivot)
        let handle = shape(MokaArtwork.handle)
        handle.lineWidth = MokaArtwork.handleWidth
        handle.lineCap = .round; handle.lineJoin = .round
        potLayers += [lower, upper, lid]
        steamLayers.append(handle)   // stroked, like the steam
        self.lid = lid
        [lower, upper, lid, handle].forEach(parent.addSublayer)
    }

    private func recolour() {
        var pot: CGColor?, coffee: CGColor?
        effectiveAppearance.performAsCurrentDrawingAppearance {
            pot = Self.potTint.cgColor
            coffee = Self.coffeeTint.cgColor
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        potLayers.forEach { $0.fillColor = pot }
        steamLayers.forEach { $0.fillColor = nil; $0.strokeColor = pot }
        coffeeLayers.forEach { $0.fillColor = coffee }
        CATransaction.commit()
    }

    // MARK: Animation

    private func removeAnimations() { allLayers.forEach { $0.removeAllAnimations() } }

    private func keyframes(_ keyPath: String, _ values: [Any], _ keyTimes: [NSNumber]? = nil, duration: CFTimeInterval) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = values
        animation.keyTimes = keyTimes
        animation.duration = duration
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        return animation
    }

    private func addAnimations(_ variant: MokaLoadingVariant) {
        let loop = variant.loopDuration
        switch variant {
        case .cup:
            // The stream drops in, the level rises under it, the stream runs out from the top, the full cup fades.
            let streamLength = MokaArtwork.cupStream.boundingBoxOfPath.height
            cupStreamMask?.add(keyframes("bounds.size.height", [0, streamLength, streamLength], [0, 0.08, 1], duration: loop), forKey: "grow")
            cupStreamMask?.add(keyframes("position.y", [0, 0, streamLength, streamLength], [0, 0.72, 0.8, 1], duration: loop), forKey: "retract")
            let empty = MokaArtwork.cupFillTravel
            cupCoffee?.add(keyframes("transform.translation.y", [empty, empty, 0, 0], [0, 0.08, 0.74, 1], duration: loop), forKey: "rise")
            cupCoffee?.add(keyframes("opacity", [1, 1, 0], [0, 0.9, 1], duration: loop), forKey: "fade")
        case .pot:
            lid?.add(keyframes("transform.rotation.z", [0, 4 * CGFloat.pi / 180, 0], duration: 0.3), forKey: "rattle")
            for (index, wisp) in wisps.enumerated() {
                let rise = keyframes("transform.translation.y", [4, -6], duration: loop)
                let fade = keyframes("opacity", [0, 1, 0], duration: loop)
                // Stagger the three wisps by half a second without delaying the first frame.
                rise.timeOffset = loop - CFTimeInterval(index) * 0.5
                fade.timeOffset = rise.timeOffset
                wisp.add(rise, forKey: "rise"); wisp.add(fade, forKey: "fade")
            }
        case .pour:
            lid?.add(keyframes("transform.rotation.z", [0, 3 * CGFloat.pi / 180, 0], duration: 0.3), forKey: "rattle")
            pourMask?.add(keyframes("bounds.size.height", [0, 112, 112, 112], [0, 0.4, 0.85, 1], duration: loop), forKey: "pour")
            pour?.add(keyframes("opacity", [1, 1, 0], [0, 0.85, 1], duration: loop), forKey: "fade")
            let times: [NSNumber] = [0, 0.45, 0.5, 0.68, 0.7, 0.88, 1]
            looseDrop?.add(keyframes("transform.translation.y", [-6, -6, -6, 16, -6, 16, 16], times, duration: loop), forKey: "fall")
            looseDrop?.add(keyframes("opacity", [0, 0, 1, 0, 1, 0, 0], times, duration: loop), forKey: "fade")
        }
    }
}
