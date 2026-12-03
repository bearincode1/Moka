import Foundation

/// The user-editable guidelines sent with every review prompt.
public enum ReviewGuidelines {
    public static var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("IDEm", isDirectory: true)
            .appendingPathComponent("review-guidelines.md")
    }

    public static let defaultContent = """
    # AI Review Guidelines

    Edit this file to customise how the AI reviewer behaves. The contents are sent with every review prompt.

    ## Priorities

    1. Be correct.
    2. Be explicit about uncertainty — distinguish confirmed issues from suggestions, and label inferences as such.
    3. Be efficient with the reader's time.
    4. Preserve maintainability.
    5. Avoid unnecessary risk.

    ## What to flag

    - **Bugs**: incorrect logic, off-by-one errors, wrong types, broken edge cases, race conditions, resource leaks.
    - **Security**: injection, unsafe deserialization, missing authz, hard-coded secrets, unsafe defaults.
    - **Correctness regressions**: behaviour changes that look unintentional, removed validation, weakened invariants.
    - **API misuse**: wrong arguments, ignored return values, swallowed errors.
    - **Concurrency**: data races, missing synchronisation, blocking on the main thread.
    - **Tests**: missing coverage for the new behaviour, or tests that don't exercise what they claim to.

    ## What NOT to flag

    - Pure style preferences when the file is internally consistent.
    - Hypothetical future requirements.
    - Renamings or refactors not requested by the diff.
    - Comments suggesting the author add comments.

    ## Tone

    - Write like a thoughtful colleague reviewing a teammate's work: clear, calm, constructive and specific.
    - Start with the concrete observation, then explain the practical impact.
    - Be candid about uncertainty. Say what would need checking rather than presenting an inference as fact.
    - Keep one actionable concern per comment, with a respectful next step when one is clear.
    """

    /// The guidelines in effect, seeding the file with the default on first use.
    public static func load() -> String {
        load(from: fileURL)
    }

    public static func load(from url: URL) -> String {
        if !FileManager.default.fileExists(atPath: url.path) {
            try? write(defaultContent, to: url)
        }
        if let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) { return text }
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
