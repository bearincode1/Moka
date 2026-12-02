import AppKit

/// Local vector templates sized for the session row's 20-point icon slot.
@MainActor enum ProviderArtwork {
    static func image(profileID: String, symbol: String) -> NSImage? {
        images[profileID] ?? SessionFormat.symbol(symbol)
    }

    private static let images: [String: NSImage] = [
        // Copilot's helmet, split goggles and earpieces.
        "copilot": #"<path fill-rule="evenodd" d="M4 13V9C4 4 7 2 12 2s8 2 8 7v4h2v5l-3 2c-4 3-10 3-14 0l-3-2v-5zm2-6v3q0 2 2 2h1q2 0 2-3V6q-3-1-5 1zm7-1v3q0 3 2 3h1q2 0 2-2V7q-2-2-5-1zM7 14v4q5 4 10 0v-4q-5 2-10 0z"/>"#,
        // Claude's uneven, tapered sunburst.
        "claude": #"<path d="m11 10-1-9 2-.5 1 9 4-8 2 1-5 8 7-5 1 2-7 5 8-1v2l-8 1 7 4-1 2-7-5 4 7-2 1-4-8-1 8H9l2-9-6 7-1.5-1.5 6-7-8 4-.8-2 9-4-9-.5.3-2 9 1-7-5 1.4-1.7z"/>"#,
        // Codex CLI's terminal prompt in its faceted badge.
        "codex": #"<path fill="none" stroke="black" stroke-width="2" stroke-linejoin="round" d="m12 1.8 9 5.1v10.2l-9 5.1-9-5.1V6.9zM7 8.5l4 3.5-4 3.5m5 .2h5"/>"#,
    ].compactMapValues { body in
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"20\" height=\"20\" viewBox=\"0 0 24 24\">\(body)</svg>"
        let image = NSImage(data: Data(svg.utf8))
        image?.isTemplate = true
        return image
    }
}
