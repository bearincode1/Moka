import Foundation
import MokaReview

public enum ReviewPostError: Error, LocalizedError {
    case stale(reviewed: String, current: String)
    case empty

    public var errorDescription: String? {
        switch self {
        case .empty:
            return "Write a comment first."
        case .stale(let reviewed, let current):
            return "This review is stale: it was made on \(String(reviewed.prefix(8))) and the request is now at \(String(current.prefix(8))). Run the review again before posting."
        }
    }
}

/// Posts accepted findings as inline comments. Nothing is ever posted without an explicit call.
public struct ReviewPoster: Sendable {
    public let backend: any ReviewBackend

    public init(backend: any ReviewBackend) { self.backend = backend }

    /// Posts every postable finding and returns the outcome per finding id. The head revision is re-checked first,
    /// so comments are never anchored to a revision that has moved on.
    @discardableResult
    public func post(number: Int, headSHA: String, findings: [ReviewFinding]) async throws -> [String: Result<Void, Error>] {
        let revisions = try await backend.revisions(number: number)
        if !headSHA.isEmpty, !revisions.head.isEmpty, revisions.head != headSHA {
            throw ReviewPostError.stale(reviewed: headSHA, current: revisions.head)
        }
        var outcomes: [String: Result<Void, Error>] = [:]
        for finding in findings where finding.isPostable {
            do {
                let body = Self.body(for: finding)
                if let removed = finding.oldLine {
                    try await backend.removedLineComment(number: number, path: finding.file, line: removed, body: body)
                } else {
                    try await backend.lineComment(number: number, path: finding.file, line: finding.line, body: body)
                }
                outcomes[finding.id] = .success(())
            } catch {
                outcomes[finding.id] = .failure(error)
            }
        }
        return outcomes
    }

    /// Posts one comment the reviewer wrote on a head-side line. Refuses when the request has moved past `headSHA`
    /// (the revision the line number belongs to) and when the text is empty.
    public func postComment(number: Int, headSHA: String, path: String, line: Int, body: String) async throws {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ReviewPostError.empty }
        let revisions = try await backend.revisions(number: number)
        if !headSHA.isEmpty, !revisions.head.isEmpty, revisions.head != headSHA {
            throw ReviewPostError.stale(reviewed: headSHA, current: revisions.head)
        }
        try await backend.lineComment(number: number, path: path, line: line, body: text)
    }

    public static func body(for finding: ReviewFinding) -> String {
        var parts: [String] = []
        if !finding.title.isEmpty { parts.append("**\(finding.title)**") }
        parts.append(finding.comment)
        if !finding.nextAction.isEmpty { parts.append("Next step: \(finding.nextAction)") }
        return parts.joined(separator: "\n\n")
    }
}
