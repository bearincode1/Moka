import AppKit

/// The small still icon a Roast session card shows before its status label. A working session shows the animated cup
/// (`MokaLoadingView`) instead; "Failed" and the two "needs you" states stay plain text, like their wording.
enum SessionStateIcon {
    static let side: CGFloat = 14

    private static let cupBody = "M4.2 7.8H14.2L13.3 15.6Q13.2 16.9 11.9 16.9H6.6Q5.2 16.9 5.1 15.6Z"
    private static let cupHandle = "M14.2 9.6C17.8 9.3 17.6 14 13.7 13.8"

    /// The cup of the loading indicator, outlined or solid, moved down by `dy`.
    private static func cup(solid: Bool, dy: CGFloat = 0) -> String {
        """
        <g transform="translate(0 \(dy))"><path d="\(cupBody)" fill="\(solid ? "#000" : "none")" stroke="#000" stroke-width="1.45" \
        stroke-linejoin="round"/><path d="\(cupHandle)" fill="none" stroke="#000" stroke-width="1.45" stroke-linecap="round"/></g>
        """
    }

    /// The drawing in a 20-unit square, in black: a bean (grinding), a steaming full cup (reviewing), a full cup on
    /// a saucer (served), an empty cup (resting).
    static func svg(for status: SessionStatus) -> String? {
        let body: String
        switch status {
        case .starting:
            body = """
            <g transform="translate(10 10.4) rotate(-32)"><ellipse rx="5" ry="7" fill="none" stroke="#000" stroke-width="1.45"/>\
            <path d="M0 -6.2C2.8 -2.4 -2.8 2.4 0 6.2" fill="none" stroke="#000" stroke-width="1.3" stroke-linecap="round"/></g>
            """
        case .doneUnreviewed:
            body = """
            <path d="M7.4 5.4q-1.3-1.7 0-3.6M11 5.4q-1.3-1.7 0-3.6" fill="none" stroke="#000" stroke-width="1.2" stroke-linecap="round"/>
            """ + cup(solid: true)
        case .done:
            body = cup(solid: true, dy: -1.6) + ##"<path d="M2.6 18.4H15.8" stroke="#000" stroke-width="1.45" stroke-linecap="round"/>"##
        case .idle:
            body = cup(solid: false)
        default:
            return nil
        }
        return #"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20">"# + body + "</svg>"
    }

    /// The status whose drawing a record shows: a request in review is still being reviewed (the steaming cup), a
    /// merged one is served, a closed one is the empty cup; otherwise the session's own status.
    static func drawnStatus(_ r: AgentSessionRecord) -> SessionStatus {
        guard SessionFormat.phaseText(r) != nil, let phase = r.reviewPhase else { return r.status }
        switch phase {
        case .inReview: return .doneUnreviewed
        case .merged: return .done
        case .closed: return .idle
        }
    }

    static func svg(for r: AgentSessionRecord) -> String? { svg(for: drawnStatus(r)) }

    @MainActor static func image(for r: AgentSessionRecord) -> NSImage? { image(for: drawnStatus(r)) }

    @MainActor private static var cache: [SessionStatus: NSImage] = [:]

    /// A template image, 14 pt, or nil for a status with no icon.
    @MainActor static func image(for status: SessionStatus) -> NSImage? {
        if let hit = cache[status] { return hit }
        guard let svg = svg(for: status), let image = NSImage(data: Data(svg.utf8)) else { return nil }
        image.size = NSSize(width: side, height: side)
        image.isTemplate = true
        cache[status] = image
        return image
    }
}
