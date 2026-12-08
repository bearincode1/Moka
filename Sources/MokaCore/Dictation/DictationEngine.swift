import AppKit

/// What a dictation engine reports while it runs.
public enum DictationEvent: Equatable {
    /// Permission was granted and audio is running.
    case started
    /// The whole transcript of this run so far; it replaces the previous partial.
    case partial(String)
    /// The whole transcript; the run is over.
    case final(String)
    /// Microphone or speech-recognition permission was refused.
    case denied
    /// The run is over; the message is for the user.
    case failed(String)
}

/// Turns speech into text. The app's engine uses the Speech framework; tests drive a fake.
@MainActor public protocol DictationEngine: AnyObject {
    /// Asks for permission if it has to, then listens. Events arrive on the main actor.
    func start(onEvent: @escaping @MainActor (DictationEvent) -> Void)
    func stop()
}

/// The engine of a process that may not dictate (`swift run` binaries, the test runner): it never listens.
@MainActor final class InertDictationEngine: DictationEngine {
    func start(onEvent: @escaping @MainActor (DictationEvent) -> Void) {}
    func stop() {}
}
