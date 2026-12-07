import AppKit
import MokaCore

/// A read-only, live transcript of one session, for surfaces outside the Agents tab (the Flows tool window).
/// It follows the session through the manager's change notifications while it is in a window.
@MainActor public final class SessionTranscriptPane: NSView {
    public let sessionID: UUID
    private let manager: SessionManager
    private var transcriptView: TranscriptView!
    private var token: SessionManager.ObserverToken?
    private lazy var changeThrottle = SessionChangeThrottle { [weak self] _ in self?.refresh() }

    public init(manager: SessionManager, sessionID: UUID) {
        self.manager = manager
        self.sessionID = sessionID
        super.init(frame: .zero)
        transcriptView = TranscriptView(context: { [weak self] in self?.makeContext() ?? Self.emptyContext })
        transcriptView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(transcriptView)
        NSLayoutConstraint.activate([
            transcriptView.leadingAnchor.constraint(equalTo: leadingAnchor), transcriptView.trailingAnchor.constraint(equalTo: trailingAnchor),
            transcriptView.topAnchor.constraint(equalTo: topAnchor), transcriptView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        refresh(forceBottom: true)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Transcript items shown (tests).
    var itemCount: Int { transcriptView.itemCount }
    private(set) var updateCount = 0

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            if token == nil {
                token = manager.addObserver { [weak self] id in
                    guard let self, id == self.sessionID else { return }
                    self.changeThrottle.submit(id)
                }
            }
            refresh()
        } else if let token {
            manager.removeObserver(token)
            self.token = nil
            changeThrottle.cancel(sessionID)
        }
    }

    public func refresh(forceBottom: Bool = false) {
        updateCount += 1
        let active = manager.sessions.first { $0.id == sessionID }?.status.isActive ?? false
        transcriptView.update(manager.transcript(sessionID).items, forceBottom: forceBottom, running: active)
    }

    private static var emptyContext: TranscriptContext {
        TranscriptContext(font: UI.Font.ui(UI.Font.base), codeFont: .monospacedSystemFont(ofSize: UI.Font.body, weight: .regular), // font-sweep: allow transcript code font
                          worktree: "", queuedUserIDs: [], onOpenFile: { _, _ in }, onAnswer: { _, _ in })
    }

    private func makeContext() -> TranscriptContext {
        var ctx = Self.emptyContext
        ctx.worktree = manager.sessions.first { $0.id == sessionID }?.worktreePath ?? ""
        return ctx
    }
}
