import AppKit

/// The microphone inside a text input: a click starts dictating into that input, another click stops. It never takes
/// the keyboard focus from the text it types into.
@MainActor public final class DictationButton: NSView {
    public static let side: CGFloat = 22
    static let idleTitle = "Dictate"
    static let activeTitle = "Stop dictation"
    private static let pulseKey = "dictationPulse"

    /// Set by the host, as `DictationController.toggle` takes them.
    public var singleLine = false
    public var editor: (() -> NSTextView?)?

    private let controller: DictationController
    private let reduceMotion: () -> Bool
    private let icon = NSImageView()
    private var observers: [NSObjectProtocol] = []

    public init(controller: DictationController? = nil,
                reduceMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }) {
        let controller = controller ?? .shared
        self.controller = controller
        self.reduceMotion = reduceMotion
        super.init(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        icon.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 12, weight: .medium)
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.side), heightAnchor.constraint(equalToConstant: Self.side),
            icon.centerXAnchor.constraint(equalTo: centerXAnchor), icon.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: DictationController.stateDidChange, object: controller, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        })
        observers.append(nc.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        })
        refresh()
    }
    @available(*, unavailable) public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    /// What a mouse click does.
    public func click() {
        guard let editor else { return }
        controller.toggle(owner: self, singleLine: singleLine, editor: editor)
    }

    /// Ends this button's run, if it has one.
    public func stopIfActive() {
        switch controller.state(for: self) {
        case .starting, .listening: controller.stop()
        case .idle, .failed: break
        }
    }

    var isPulsing: Bool { layer?.animation(forKey: Self.pulseKey) != nil }

    public override var acceptsFirstResponder: Bool { false }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    public override func mouseDown(with event: NSEvent) { click() }
    public override func accessibilityPerformPress() -> Bool { click(); return true }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stopIfActive() }
    }

    private func refresh() {
        let theme = ChromeTheme.current(for: self)
        let state = controller.state(for: self)
        let active = state == .starting || state == .listening
        icon.contentTintColor = active ? theme.accent : theme.secondaryText
        if case .failed(let message) = state { toolTip = message } else { toolTip = active ? Self.activeTitle : Self.idleTitle }
        setAccessibilityLabel(active ? Self.activeTitle : Self.idleTitle)
        if state == .listening, !reduceMotion() {
            guard !isPulsing else { return }
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1
            pulse.toValue = 0.45
            pulse.duration = 0.9
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            layer?.add(pulse, forKey: Self.pulseKey)
        } else {
            layer?.removeAnimation(forKey: Self.pulseKey)
        }
    }
}
