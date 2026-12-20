import Foundation

/// The coffee vocabulary of Moka's agents (every theme speaks it since Folio II).
enum RoastWording {
    /// Heading of the empty Agents screen.
    static let emptyAgents = "Nothing brewing"

    /// Under the pot in a session that is starting with nothing in its transcript yet.
    static let startingNote = "Heating up…"

    /// The status's coffee name where it has one. "Needs you" and "Failed" stay plain, and a status added later keeps
    /// `today`, its existing label.
    static func label(for status: SessionStatus, today: String) -> String {
        switch status {
        case .starting: return "Grinding…"
        case .working: return "Brewing…"
        case .doneUnreviewed: return "Reviewing"
        case .done: return "Served"
        case .idle: return "Resting"
        default: return today
        }
    }
}
