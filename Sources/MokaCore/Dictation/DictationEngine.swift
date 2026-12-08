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

/// Whether this process may ask for the microphone at all. macOS ends a process that asks without usage strings,
/// which is every `swift run` binary and the test runner.
public enum DictationAvailability {
    public static let usageKeys = ["NSMicrophoneUsageDescription", "NSSpeechRecognitionUsageDescription"]

    /// True only for an `.app` bundle whose Info.plist has both usage strings, non-empty.
    public static func bundleAllows(bundleURL: URL, info: [String: Any]?) -> Bool {
        guard bundleURL.pathExtension == "app", let info else { return false }
        return usageKeys.allSatisfy { !((info[$0] as? String) ?? "").isEmpty }
    }
}
