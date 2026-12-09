import AppKit

public enum DictationState: Equatable { case idle, starting, listening, failed(String) }

/// The one dictation run of the app: which input it types into, where its words go, and what ends it. It only ever
/// changes the range it inserted itself, and it never sends or saves anything.
@MainActor public final class DictationController {
    /// The app's controller. Inert until the app installs a real engine at launch; tests replace it.
    public static var shared = DictationController(engine: InertDictationEngine(), isAvailable: { false })
    /// Posted (object: the controller) whenever a state changes.
    public static let stateDidChange = Notification.Name("MokaDictationStateDidChange")

    /// Called when permission is refused, so the app can point at System Settings.
    public var onDenied: (() -> Void)?

    private let engine: DictationEngine
    private let available: () -> Bool
    private weak var owner: NSView?
    private weak var textView: NSTextView?
    private var current: DictationState = .idle
    /// Events of an earlier run carry an older number and are dropped.
    private var run = 0
    /// What the run has put in the text so far; before its first words, the selection they will replace.
    private var dictated = NSRange(location: 0, length: 0)
    private var hasInserted = false
    private var needsSpace = false
    private var singleLine = false
    private var applying = false
    private var observers: [NSObjectProtocol] = []
    private var resignObserver: NSObjectProtocol?

    public init(engine: DictationEngine, isAvailable: @escaping () -> Bool) {
        self.engine = engine
        available = isAvailable
        resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil,
                                                                queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { if self?.current == .listening { self?.stop() } }
        }
    }

    deinit { if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) } }

    public var isAvailable: Bool { available() }

    public func state(for owner: NSView) -> DictationState { owner === self.owner ? current : .idle }

    private var isRunning: Bool { current == .starting || current == .listening }

    /// Starts on `owner` (stopping a run elsewhere), or stops if `owner` is the one running.
    /// `editor` focuses the input and returns the text view to type into (a field's field editor, or the text view).
    public func toggle(owner: NSView, singleLine: Bool, editor: @escaping () -> NSTextView?) {
        guard isAvailable else { return }
        let wasRunningHere = isRunning && owner === self.owner
        stop()
        guard !wasRunningHere, let view = editor() else { return }
        run += 1
        let id = run
        self.owner = owner
        textView = view
        self.singleLine = singleLine
        dictated = view.selectedRange()
        hasInserted = false
        let text = view.string as NSString
        needsSpace = dictated.location > 0 && dictated.location <= text.length
            && !(Character(UnicodeScalar(text.character(at: dictated.location - 1)) ?? " ").isWhitespace)
        watch(view)
        set(.starting)
        engine.start { [weak self] event in self?.handle(event, run: id) }
    }

    /// Ends the run and keeps what was recognised so far.
    public func stop() {
        guard isRunning else { return }
        engine.stop()
        finish(.idle)
    }

    // MARK: Run

    private func handle(_ event: DictationEvent, run id: Int) {
        guard id == run, isRunning else { return }
        switch event {
        case .started: set(.listening)
        case .partial(let text): apply(text)
        case .final(let text): apply(text); finish(.idle)
        case .denied: finish(.idle); onDenied?()
        case .failed(let message): finish(.failed(message))
        }
    }

    /// Puts the transcript where the previous one was.
    private func apply(_ transcript: String) {
        guard let view = textView else { return }
        var text = transcript
        if singleLine { text = text.components(separatedBy: .newlines).joined(separator: " ") }
        let heard = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let insert = heard ? (needsSpace ? " " : "") + text : ""
        if insert.isEmpty, !hasInserted { return }   // nothing heard yet: the selection stays as the user left it
        let before = (view.string as NSString).length
        // The text changed under the run without a word from the view: its range is no longer the run's to edit.
        guard NSMaxRange(dictated) <= before else { stop(); return }
        applying = true
        view.insertText(insert, replacementRange: dictated)
        applying = false
        // What the run holds is what the view took, which is nothing when it refused the edit.
        let grown = (view.string as NSString).length - before
        let wanted = (insert as NSString).length
        if grown == wanted - dictated.length { hasInserted = true }
        dictated = NSRange(location: dictated.location, length: max(0, dictated.length + grown))
    }

    private func finish(_ state: DictationState) {
        run += 1
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        textView = nil
        set(state)
    }

    private func set(_ state: DictationState) {
        current = state
        NotificationCenter.default.post(name: Self.stateDidChange, object: self)
    }

    /// The user typing or moving the cursor takes the input back: the run ends with its text as it stands.
    private func watch(_ view: NSTextView) {
        for name in [NSText.didChangeNotification, NSTextView.didChangeSelectionNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: view, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { if let self, !self.applying { self.stop() } }
            })
        }
    }
}
