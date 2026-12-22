import AppKit

/// The Folio II line icons: 24 x 24 canvases, 1.5 pt round strokes, a 16 % fill on closed shapes. Drawn black, they
/// are used as template masks and take the tint of the view that shows them, so one set serves every theme.
/// Generated from docs/superpowers/mockups/folio-ii/assets/icons; regenerate rather than edit by hand.
public enum FolioIcons {
    public static let names: [String] = svg.keys.sorted()

    @MainActor private static var cache: [String: NSImage] = [:]

    /// A fresh template copy of the named icon at `size` points (callers may resize or tint it), or nil.
    @MainActor public static func image(_ name: String, size: CGFloat = 20) -> NSImage? {
        let base: NSImage
        if let hit = cache[name] { base = hit } else {
            guard let text = svg[name], let img = NSImage(data: Data(text.utf8)) else { return nil }
            img.isTemplate = true
            cache[name] = img
            base = img
        }
        guard let copy = base.copy() as? NSImage else { return nil }
        copy.size = NSSize(width: size, height: size)
        copy.isTemplate = true
        copy.accessibilityDescription = name
        return copy
    }

    /// The internal sample badge of the prototype. Not the app's brand mark: Moka keeps its Dock icon.
    public static let markSVG = ###"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100" width="100" height="100"><rect width="100" height="100" rx="27" fill="#bb4228"/><g fill="#fff5da"><path d="M24 26h54l-9 15H42v11h21l-9 14H42v13H24Z"></path><path d="M54 79 74 48v31Z"></path></g></svg>"###

    // BEGIN Folio icons
    static let svg: [String: String] = [
        "agents": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M3 9h15v5q0 6-6 6H9q-6 0-6-6zM18 10h2a3 3 0 0 1 0 6h-2M7 3v2m5-3v3"/></svg>"###,
        "arrow": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M12 20V4m-7 7 7-7 7 7"/></svg>"###,
        "back": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="m15 6-6 6 6 6"/></svg>"###,
        "bell": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M4 17h16l-2-4V9a6 6 0 0 0-12 0v4zM10 21h4"/></svg>"###,
        "both": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="m8 8 4-4 4 4m-8 8 4 4 4-4"/></svg>"###,
        "branch": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M6 3v12m3 3a3 3 0 1 1-6 0 3 3 0 0 1 6 0Zm12-12a3 3 0 1 1-6 0 3 3 0 0 1 6 0Zm-3 3c0 7-5 9-9 9"/></svg>"###,
        "check": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="m4 12 5 5L20 6"/></svg>"###,
        "close": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M6 6l12 12M6 18 18 6"/></svg>"###,
        "cup": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M3 9h15v5q0 6-6 6H9q-6 0-6-6zM18 10h2a3 3 0 0 1 0 6h-2M7 3v2m5-3v3"/></svg>"###,
        "compose": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M12 4H5Q3 4 3 6v13q0 2 2 2h13q2 0 2-2v-7M18.5 2.5l3 3L12 15l-4 1 1-4z"/></svg>"###,
        "db": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M4 6a8 3 0 1 1 16 0 8 3 0 1 1-16 0M4 6v12a8 3 0 0 0 16 0V6M4 12a8 3 0 0 0 16 0"/></svg>"###,
        "doc": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M5 2h9l5 5v15H5zM14 2v6h5M9 12h6m-6 4h5"/></svg>"###,
        "done": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M22 12a10 10 0 1 1-20 0 10 10 0 0 1 20 0ZM7 12l3 3 6-6"/></svg>"###,
        "down": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="m6 9 6 6 6-6"/></svg>"###,
        "folder": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M2 7V5a1 1 0 0 1 1-1h6l3 3h8a2 2 0 0 1 2 2v9q0 2-2 2H4q-2 0-2-2Z"/></svg>"###,
        "git": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M6 8v8m3-11a3 3 0 1 1-6 0 3 3 0 0 1 6 0Zm0 14a3 3 0 1 1-6 0 3 3 0 0 1 6 0Zm12 0a3 3 0 1 1-6 0 3 3 0 0 1 6 0ZM18 16V9q0-4-4-4h-1m3-3-3 3 3 3"/></svg>"###,
        "live": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M22 12a10 10 0 1 1-10-10M12 6v6l4 2"/></svg>"###,
        "lock": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M5 10h14v11H5zM8 10V7a4 4 0 1 1 8 0v3"/></svg>"###,
        "map": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M3 3h6v6H3zM15 15h6v6h-6zM9 6h6q3 0 3 3v6M6 9v9h5"/></svg>"###,
        "more": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="4" d="M5 12h.2M12 12h.2M19 12h.2"/></svg>"###,
        "next": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="m9 6 6 6-6 6"/></svg>"###,
        "open": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M14 3h7v7m0-7L10 14m0-10H4a1 1 0 0 0-1 1v15q0 1 1 1h15q1 0 1-1v-6"/></svg>"###,
        "panel": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M5 4h14q2 0 2 2v12q0 2-2 2H5q-2 0-2-2V6q0-2 2-2ZM9 4v16"/></svg>"###,
        "pause": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M22 12a10 10 0 1 1-20 0 10 10 0 0 1 20 0ZM10 9v6m4-6v6"/></svg>"###,
        "play": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M6 4v16l14-8z"/></svg>"###,
        "plus": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M12 4v16M4 12h16"/></svg>"###,
        "pulse": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M2 12h5l3-9 4 18 3-9h5"/></svg>"###,
        "recipes": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M5 3h15v18H5Q2 21 2 18V6q0-3 3-3ZM7 3v18M10 7h7"/></svg>"###,
        "refresh": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M20 11a8 8 0 1 0-1 5m1-12v7h-6"/></svg>"###,
        "right": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M5 4h14q2 0 2 2v12q0 2-2 2H5q-2 0-2-2V6q0-2 2-2ZM15 4v16"/></svg>"###,
        "search": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M17 10a7 7 0 1 1-14 0 7 7 0 0 1 14 0Zm-2 5 6 6"/></svg>"###,
        "settings": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="m9 4 1-2h4l1 2 2 1 2-.2 2 3.5-1.5 2v3L21 16l-2 3.4-2-.4-2 1-1 2h-4l-1-2-2-1-2 .4L3 16l1.5-2.7v-3L3 8.3l2-3.5L7 5ZM16 12a4 4 0 1 1-8 0 4 4 0 0 1 8 0"/></svg>"###,
        "steps": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M8 5h13M8 12h13M8 19h13M3 5h.5M3 12h.5M3 19h.5"/></svg>"###,
        "tasks": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M9 4H5Q3 4 3 6v13q0 2 2 2h13q2 0 2-2V6q0-2-2-2h-3M8 3h7v4H8zM8 13l3 3 5-5"/></svg>"###,
        "terminal": ###"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" fill-opacity=".16" stroke="#000000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="1.5" d="M3 4h18v16H3zM7 9l3 3-3 3m6 0h4"/></svg>"###,
    ]
    // END Folio icons

    /// Folio line icons standing in for the SF Symbols the app's controls name: the one list of them.
    public static let symbolMap: [String: String] = [
        "xmark": "close", "arrow.clockwise": "refresh", "plus": "plus", "play": "play", "play.fill": "play",
        "pause": "pause", "pause.fill": "pause", "pause.circle": "pause",
        "chevron.down": "down", "chevron.right": "next", "chevron.left": "back", "chevron.up.chevron.down": "both",
        "arrow.up.forward.square": "open", "magnifyingglass": "search", "gearshape": "settings", "terminal": "terminal",
        "apple.terminal": "terminal", "folder": "folder", "doc": "doc", "doc.text": "doc", "ellipsis": "more", "checkmark": "check", "bell": "bell",
        "lock": "lock", "sidebar.left": "panel", "sidebar.right": "right", "arrow.triangle.branch": "branch",
        "arrow.up": "arrow", "checkmark.diamond": "done",
        "cylinder.split.1x2": "db", "cylinder": "db", "list.bullet": "tasks", "checkmark.circle": "done",
    ]

    /// The arrow at the right end of a pop-up button or field, the same in every kind: "both" (a choice among values)
    /// or "down" (a menu). `right`: where the arrow's box ends.
    @MainActor public static func drawArrow(_ name: String = "both", right: CGFloat, midY: CGFloat, size: CGFloat = 13, colour: NSColor) {
        guard let icon = image(name, size: size)?.tinted(colour) else { return }
        icon.draw(in: NSRect(x: right - size, y: midY - size / 2, width: size, height: size), from: .zero, operation: .sourceOver,
                  fraction: 1, respectFlipped: true, hints: nil)
    }

    /// The Folio icon for an SF Symbol name at `pointSize` (drawn 4/3 larger, as line icons read lighter), or nil.
    @MainActor public static func image(forSymbol symbol: String, pointSize: CGFloat) -> NSImage? {
        guard let name = symbolMap[symbol] else { return nil }
        return image(name, size: (pointSize * 4 / 3).rounded())
    }
}
