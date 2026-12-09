import Foundation

/// The coffee vocabulary of the Roast themes. Other themes keep today's labels.
enum RoastWording {
    /// Heading of the empty Agents screen under a Roast theme.
    static let emptyAgents = "Nothing brewing"

    /// Under the pot in a session that is starting with nothing in its transcript yet.
    static func startingNote(roast: Bool) -> String { roast ? "Heating up…" : "Starting the agent…" }

    /// `today` unchanged unless `roast` is set and the status has a coffee name. "Needs you" and "Failed" stay plain,
    /// and a status added later keeps its existing label.
    static func label(for status: SessionStatus, roast: Bool, today: String) -> String {
        guard roast else { return today }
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
