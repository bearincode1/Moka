import CryptoKit
import Foundation

/// The user-editable guidelines sent with every review prompt.
public enum ReviewGuidelines {
    public static var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Moka", isDirectory: true)
            .appendingPathComponent("review-guidelines.md")
    }

    public static let defaultContent = """
    # AI Review Guidelines

    Edit this file to tell the AI reviewer what matters to you. It is sent with every review, next to Moka's own rules, \
    which say what counts as a finding and how serious it is. The review level in Settings decides which kinds of issues \
    are reported at all.

    ## What to flag

    - **Bugs**: wrong logic, off-by-one errors, broken edge cases, race conditions, resource leaks.
    - **Security**: injection, missing authorization, hard-coded secrets, unsafe defaults.
    - **Regressions**: behavior changes that look unintended, removed validation, weakened invariants.
    - **API misuse**: wrong arguments, ignored return values, swallowed errors.
    - **Tests that prove nothing**: tests that do not exercise what they claim to.

    ## What not to flag

    - Style, when the file is consistent with itself.
    - Hypothetical future requirements.
    - Refactors the change does not need.
    - Missing comments.

    ## Tone

    - Write like a colleague reviewing a teammate's work: clear, calm and specific.
    - Start with what happens, then say who it affects and how.
    - One concern per comment, with the next step.
    """

    /// The default of earlier versions, by its SHA-256. A file nobody edited follows the current default.
    private static let formerDefault = "0cba963a70fe8f10dc01ecd2e9ceebe897f846402ca60f98453965f227e3b959"

    /// The guidelines in effect, seeding the file with the default on first use.
    public static func load() -> String {
        load(from: fileURL)
    }

    public static func load(from url: URL) -> String {
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else {
            if !FileManager.default.fileExists(atPath: url.path) { try? write(defaultContent, to: url) }
            return defaultContent
        }
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == formerDefault else { return text }
        try? write(defaultContent, to: url)
        return defaultContent
    }

    public static func resetToDefault() throws {
        try write(defaultContent, to: fileURL)
    }

    private static func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: .atomic)
    }
}
