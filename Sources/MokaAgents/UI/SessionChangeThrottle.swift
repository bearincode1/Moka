import Foundation

/// Delivers the first change immediately and coalesces later changes per session.
@MainActor
public final class SessionChangeThrottle {
    private let onChange: (UUID) -> Void
    private var nextFire: [UUID: DispatchTime] = [:]
    private var pending: [UUID: DispatchWorkItem] = [:]

    public init(onChange: @escaping (UUID) -> Void) {
        self.onChange = onChange
    }

    public func submit(_ id: UUID) {
        guard pending[id] == nil else { return }
        if let deadline = nextFire[id], DispatchTime.now() < deadline {
            let work = DispatchWorkItem { [weak self] in self?.fire(id) }
            pending[id] = work
            DispatchQueue.main.asyncAfter(deadline: deadline, execute: work)
        } else {
            fire(id)
        }
    }

    public func cancel(_ id: UUID) {
        pending.removeValue(forKey: id)?.cancel()
        nextFire[id] = nil
    }

    public func cancelAll() {
        for work in pending.values { work.cancel() }
        pending.removeAll()
        nextFire.removeAll()
    }

    private func fire(_ id: UUID) {
        pending[id] = nil
        nextFire[id] = nil
        // A long conversation takes longer to lay out: the more it costs, the less often, so that typing in the editor
        // keeps most of the main thread while an agent streams.
        let start = DispatchTime.now()
        onChange(id)
        let cost = DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds
        nextFire[id] = .now() + .nanoseconds(Int(min(max(50_000_000, cost * 3), 400_000_000)))
    }
}
