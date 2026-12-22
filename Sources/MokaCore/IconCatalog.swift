import AppKit

/// The tool icons. Folio II draws them as tinted line icons (see `IconCatalog.folioSource`). The enamel SVGs below
/// are the pre-Folio Roast set, kept as data for reference and no longer served.
public enum ToolIcon: String, CaseIterable, Sendable {
    case agents, project, tasks, git, terminal, problems, database, details, run, debug, stop, search, settings, compose, filter,
    review, structure, tests, find, workflows, newSession, beans, containers
}

public enum IconCatalog {
    private static let iconSize: CGFloat = 20

    /// Folio II drawing for each tool: a line icon from `FolioIcons`, or an SF Symbol of matching weight where the set
    /// has no drawing. One repertoire for every theme and appearance.
    public static func folioSource(_ icon: ToolIcon) -> (folio: String?, symbol: String) {
        switch icon {
        case .agents: return ("agents", "cup.and.saucer")
        case .project: return ("folder", "folder")
        case .tasks: return ("tasks", "checklist")
        case .git: return ("branch", "arrow.triangle.branch")
        case .review: return ("git", "arrow.triangle.pull")
        case .terminal: return ("terminal", "apple.terminal")
        case .database: return ("db", "cylinder")
        case .details: return ("panel", "sidebar.right")
        case .run: return ("play", "play")
        case .search, .find: return ("search", "magnifyingglass")
        case .settings: return ("settings", "gearshape")
        case .workflows: return ("recipes", "book.closed")
        case .newSession: return ("plus", "plus")
        case .compose: return ("compose", "square.and.pencil")
        case .beans: return ("cup", "cup.and.saucer")
        case .tests: return ("done", "checkmark.circle")
        case .problems: return (nil, "exclamationmark.circle")
        case .debug: return (nil, "ladybug")
        case .stop: return (nil, "stop")
        case .filter: return (nil, "line.3.horizontal.decrease")
        case .structure: return (nil, "list.bullet.indent")
        case .containers: return (nil, "shippingbox")
        }
    }

    /// The Folio II icon (20 x 20 pt template image) for any theme: callers tint it through `contentTintColor` or
    /// the template rendering of the view that shows it. Each call returns a fresh copy, so callers may resize it.
    /// `theme` no longer changes the drawing; it is kept so every call site reads the same.
    @MainActor public static func image(_ icon: ToolIcon, for theme: Theme) -> NSImage? {
        image(icon, size: iconSize)
    }

    @MainActor public static func image(_ icon: ToolIcon, size: CGFloat) -> NSImage? {
        let source = folioSource(icon)
        if let name = source.folio, let img = FolioIcons.image(name, size: size) { return img }
        let config = NSImage.SymbolConfiguration(pointSize: (size * 0.75).rounded(), weight: .regular)
        guard let img = NSImage(systemSymbolName: source.symbol, accessibilityDescription: icon.rawValue)?
            .withSymbolConfiguration(config) else { return nil }
        img.isTemplate = true
        return img
    }

    /// The Folio II icon for the theme in effect (per `NSApp.effectiveAppearance`); `fallbackSymbol` is used only
    /// when neither a line icon nor the mapped symbol exists.
    @MainActor public static func image(_ icon: ToolIcon, fallbackSymbol: String) -> NSImage? {
        image(icon, size: iconSize) ?? NSImage(systemSymbolName: fallbackSymbol, accessibilityDescription: nil)
    }

    @MainActor static func image(_ icon: ToolIcon, fallbackSymbol: String, theme: Theme) -> NSImage? {
        image(icon, fallbackSymbol: fallbackSymbol)
    }

    // BEGIN enamel tool icons, generated from the Roast theme SVGs
    static let svg: [String: String] = [
        "dark/containers": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M2.8 6.6 10 3l7.2 3.6v7.6L10 17.8l-7.2-3.6Z" fill="#5E98C2"/><path d="M2.8 6.6 10 10.2l7.2-3.6L10 3Z" fill="#93BEDC"/><path d="M10 10.2v7.4M6.2 4.9l7.2 3.6" fill="none" stroke="#F5ECDE" stroke-width="1.3" opacity=".75"/></svg>"###,
        "light/containers": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M2.8 6.6 10 3l7.2 3.6v7.6L10 17.8l-7.2-3.6Z" fill="#4F89B4"/><path d="M2.8 6.6 10 10.2l7.2-3.6L10 3Z" fill="#86B2D3"/><path d="M10 10.2v7.4M6.2 4.9l7.2 3.6" fill="none" stroke="#FBF5EA" stroke-width="1.3" opacity=".75"/></svg>"###,
        "dark/agents": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><defs><linearGradient id="rbd" x1="0" y1="0" x2="0" y2="1"><stop offset="0.0000" stop-color="#7FAF6A"/><stop offset="0.1667" stop-color="#7FAF6A"/><stop offset="0.1667" stop-color="#D9AE55"/><stop offset="0.3333" stop-color="#D9AE55"/><stop offset="0.3333" stop-color="#D9874E"/><stop offset="0.5000" stop-color="#D9874E"/><stop offset="0.5000" stop-color="#C9675E"/><stop offset="0.6667" stop-color="#C9675E"/><stop offset="0.6667" stop-color="#A774A0"/><stop offset="0.8333" stop-color="#A774A0"/><stop offset="0.8333" stop-color="#5E98C2"/><stop offset="1.0000" stop-color="#5E98C2"/></linearGradient></defs><path d="M10 1.5C10.8 6.6 13.4 9.2 18.5 10 13.4 10.8 10.8 13.4 10 18.5 9.2 13.4 6.6 10.8 1.5 10 6.6 9.2 9.2 6.6 10 1.5Z" fill="url(#rbd)"/></svg>"###,
        "dark/beans": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><g transform="translate(7 11.6) rotate(-32)"><ellipse rx="4.3" ry="6.2" fill="#D9874E"/><path d="M0 -5.6C2.37 -2.17 -2.37 2.17 0 5.6" fill="none" stroke="#F5ECDE" stroke-width="1.1" stroke-linecap="round"/></g><g transform="translate(14 7.6) rotate(28)"><ellipse rx="3.5" ry="5.1" fill="#B4672F"/><path d="M0 -4.5C1.93 -1.78 -1.93 1.78 0 4.5" fill="none" stroke="#F5ECDE" stroke-width="1" stroke-linecap="round"/></g></svg>"###,
        "dark/compose": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><rect x="2.5" y="4" width="13" height="13" rx="3.4" fill="#D9AE55"/><path d="m9.2 11.3.5-2.4 6.2-6.2a1.4 1.4 0 0 1 2 2l-6.2 6.2Z" fill="#B4672F"/></svg>"###,
        "dark/database": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M3.5 5v10c0 1.5 2.9 2.6 6.5 2.6s6.5-1.1 6.5-2.6V5Z" fill="#5E98C2"/><ellipse cx="10" cy="5" rx="6.5" ry="2.6" fill="#93BEDC"/><path d="M3.5 10.2c0 1.5 2.9 2.6 6.5 2.6s6.5-1.1 6.5-2.6" fill="none" stroke="#F5ECDE" stroke-width="1.3" opacity=".75"/></svg>"###,
        "dark/debug": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M4 9.5h-2M18 9.5h-2M4.6 14.8 2.8 16M15.4 14.8l1.8 1.2M4.6 5.6 3 4.5M15.4 5.6 17 4.5" stroke="#B4672F" stroke-width="1.6" stroke-linecap="round"/><rect x="5" y="4.5" width="10" height="13" rx="5" fill="#D9874E"/><path d="M7.5 5.5a2.5 2.5 0 0 1 5 0Z" fill="#B4672F"/><path d="M5.2 10.5h9.6" stroke="#F5ECDE" stroke-width="1.5"/></svg>"###,
        "dark/details": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><rect x="2.5" y="3" width="15" height="14" rx="3.6" fill="#A774A0"/><rect x="11.5" y="3" width="6" height="14" rx="0" fill="#84567E"/><path d="M5.2 7.5h3.6M5.2 10.5h3.6M5.2 13.5h2" stroke="#F5ECDE" stroke-width="1.5" stroke-linecap="round"/></svg>"###,
        "dark/filter": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><rect x="2.5" y="4" width="15" height="2.6" rx="1.3" fill="#7FAF6A"/><rect x="5" y="8.7" width="10" height="2.6" rx="1.3" fill="#D9AE55"/><rect x="7.5" y="13.4" width="5" height="2.6" rx="1.3" fill="#D9874E"/></svg>"###,
        "dark/find": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><rect x="2.5" y="2" width="11.5" height="14.5" rx="2.8" fill="#A774A0"/><path d="M5.3 6h6M5.3 9h3.6" stroke="#F5ECDE" stroke-width="1.5" stroke-linecap="round"/><path d="m15.6 15.6 2.2 2.2" stroke="#84567E" stroke-width="2.4" stroke-linecap="round"/><circle cx="12.9" cy="12.9" r="4.1" fill="#84567E"/><circle cx="12.9" cy="12.9" r="2.5" fill="#F5ECDE" opacity=".7"/></svg>"###,
        "dark/flows": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M10 7.2v2.4M4.8 12.4v-1.6a1 1 0 0 1 1-1h8.4a1 1 0 0 1 1 1v1.6" fill="none" stroke="#B4672F" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/><rect x="6.3" y="1.8" width="7.4" height="5.4" rx="1.7" fill="#D9874E"/><rect x="1.8" y="12.4" width="6" height="5.6" rx="1.7" fill="#D9AE55"/><rect x="12.2" y="12.4" width="6" height="5.6" rx="1.7" fill="#7FAF6A"/></svg>"###,
        "dark/git": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M6 6.5v7M14 8.5c0 3.6-8 2.2-8 5" fill="none" stroke="#A774A0" stroke-width="2" stroke-linecap="round"/><circle cx="6" cy="4.6" r="2.6" fill="#A774A0"/><circle cx="6" cy="15.4" r="2.6" fill="#84567E"/><circle cx="14" cy="6.6" r="2.6" fill="#D9874E"/></svg>"###,
        "dark/newSession": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><g transform="translate(8.4 11.4) rotate(-32)"><ellipse rx="5.4" ry="7.4" fill="#D9874E"/><path d="M0 -6.8C2.97 -2.59 -2.97 2.59 0 6.8" fill="none" stroke="#F5ECDE" stroke-width="1.2" stroke-linecap="round"/></g><circle cx="15.2" cy="4.6" r="3.9" fill="#B4672F" stroke="#F5ECDE" stroke-width="1"/><path d="M15.2 2.7v3.8M13.3 4.6h3.8" stroke="#F5ECDE" stroke-width="1.3" stroke-linecap="round"/></svg>"###,
        "dark/problems": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><circle cx="10" cy="10" r="7.8" fill="#C9675E"/><rect x="9.05" y="5.4" width="1.9" height="6" rx=".95" fill="#F5ECDE"/><circle cx="10" cy="13.9" r="1.1" fill="#F5ECDE"/></svg>"###,
        "dark/project": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M2 5.6A1.6 1.6 0 0 1 3.6 4h3.9l1.7 1.8h7.2A1.6 1.6 0 0 1 18 7.4V9H2Z" fill="#B08532"/><rect x="2" y="7.2" width="16" height="9.6" rx="2.2" fill="#D9AE55"/><path d="M5 10.6h4.5" stroke="#F5ECDE" stroke-width="1.5" stroke-linecap="round"/></svg>"###,
        "dark/review": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M5.2 7v6.2M14.8 13.2V8.4a2.6 2.6 0 0 0-2.6-2.6H9M11.2 3.5 8.9 5.8l2.3 2.3" fill="none" stroke="#7FAF6A" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"/><circle cx="5.2" cy="4.6" r="2.5" fill="#7FAF6A"/><circle cx="5.2" cy="15.4" r="2.5" fill="#5E8C4C"/><circle cx="14.8" cy="15.4" r="2.5" fill="#7FAF6A"/></svg>"###,
        "dark/run": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M6 3.9v12.2c0 .8.9 1.3 1.6.8l9.2-6.1c.6-.4.6-1.2 0-1.6L7.6 3.1C6.9 2.6 6 3.1 6 3.9Z" fill="#7FAF6A"/></svg>"###,
        "dark/search": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="m12.6 12.6 4.2 4.2" stroke="#5E98C2" stroke-width="2.6" stroke-linecap="round"/><circle cx="8.6" cy="8.6" r="5.8" fill="#93BEDC"/><circle cx="8.6" cy="8.6" r="3.4" fill="#F5ECDE" opacity=".55"/></svg>"###,
        "dark/settings": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M3 6.5h14M3 13.5h14" stroke="#CDBFAD" stroke-width="1.8" stroke-linecap="round" opacity=".5"/><circle cx="12.5" cy="6.5" r="2.7" fill="#D9AE55"/><circle cx="7.5" cy="13.5" r="2.7" fill="#A774A0"/></svg>"###,
        "dark/stop": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><rect x="3.5" y="3.5" width="13" height="13" rx="3.6" fill="#C9675E"/></svg>"###,
        "dark/structure": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M4.6 6.4v8.6c0 .5.4.9.9.9H8M4.6 10.4H8" fill="none" stroke="#457CA5" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"/><rect x="2" y="2.6" width="12" height="3.8" rx="1.9" fill="#5E98C2"/><rect x="7.6" y="8.5" width="10.4" height="3.8" rx="1.9" fill="#93BEDC"/><rect x="7.6" y="14" width="7.6" height="3.8" rx="1.9" fill="#93BEDC"/></svg>"###,
        "dark/tasks": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><rect x="2.5" y="2.5" width="15" height="15" rx="4.5" fill="#7FAF6A"/><path d="m6.3 10.2 2.5 2.4 4.9-5.3" fill="none" stroke="#F5ECDE" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg>"###,
        "dark/terminal": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><rect x="2" y="3.5" width="16" height="13" rx="3.4" fill="#5E98C2"/><path d="m5.6 8 2.3 2-2.3 2M10.2 12.3h3.8" fill="none" stroke="#F5ECDE" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/></svg>"###,
        "dark/tests": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M7.9 3.5v4.1L3.5 15c-.7 1.1.1 2.6 1.4 2.6h10.2c1.3 0 2.1-1.5 1.4-2.6l-4.4-7.4V3.5Z" fill="#D9AE55"/><path d="M5.3 12h9.4l1.8 3c.7 1.1-.1 2.6-1.4 2.6H4.9c-1.3 0-2.1-1.5-1.4-2.6Z" fill="#B08532"/><rect x="6.6" y="2" width="6.8" height="2.3" rx="1.15" fill="#B08532"/><circle cx="8.6" cy="14.9" r="1.1" fill="#F5ECDE"/><circle cx="11.8" cy="15.6" r=".75" fill="#F5ECDE"/></svg>"###,
        "dark/workflows": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M11.4 15.8h3.2a1.6 1.6 0 0 0 1.6-1.6V5.8a1.6 1.6 0 0 0-1.6-1.6h-2.4M13.8 2.4l-1.8 1.8 1.8 1.8" fill="none" stroke="#B4672F" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/><rect x="1.8" y="2" width="9.2" height="4.4" rx="2.2" fill="#A774A0"/><rect x="1.8" y="7.8" width="9.2" height="4.4" rx="2.2" fill="#D9AE55"/><rect x="1.8" y="13.6" width="9.2" height="4.4" rx="2.2" fill="#7FAF6A"/></svg>"###,
        "light/agents": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><defs><linearGradient id="rbl" x1="0" y1="0" x2="0" y2="1"><stop offset="0.0000" stop-color="#6A9E55"/><stop offset="0.1667" stop-color="#6A9E55"/><stop offset="0.1667" stop-color="#D0A043"/><stop offset="0.3333" stop-color="#D0A043"/><stop offset="0.3333" stop-color="#CF7A40"/><stop offset="0.5000" stop-color="#CF7A40"/><stop offset="0.5000" stop-color="#BE5A51"/><stop offset="0.6667" stop-color="#BE5A51"/><stop offset="0.6667" stop-color="#96638F"/><stop offset="0.8333" stop-color="#96638F"/><stop offset="0.8333" stop-color="#4F89B4"/><stop offset="1.0000" stop-color="#4F89B4"/></linearGradient></defs><path d="M10 1.5C10.8 6.6 13.4 9.2 18.5 10 13.4 10.8 10.8 13.4 10 18.5 9.2 13.4 6.6 10.8 1.5 10 6.6 9.2 9.2 6.6 10 1.5Z" fill="url(#rbl)"/></svg>"###,
        "light/beans": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><g transform="translate(7 11.6) rotate(-32)"><ellipse rx="4.3" ry="6.2" fill="#CF7A40"/><path d="M0 -5.6C2.37 -2.17 -2.37 2.17 0 5.6" fill="none" stroke="#FBF5EA" stroke-width="1.1" stroke-linecap="round"/></g><g transform="translate(14 7.6) rotate(28)"><ellipse rx="3.5" ry="5.1" fill="#A95C26"/><path d="M0 -4.5C1.93 -1.78 -1.93 1.78 0 4.5" fill="none" stroke="#FBF5EA" stroke-width="1" stroke-linecap="round"/></g></svg>"###,
        "light/compose": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><rect x="2.5" y="4" width="13" height="13" rx="3.4" fill="#D0A043"/><path d="m9.2 11.3.5-2.4 6.2-6.2a1.4 1.4 0 0 1 2 2l-6.2 6.2Z" fill="#A95C26"/></svg>"###,
        "light/database": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M3.5 5v10c0 1.5 2.9 2.6 6.5 2.6s6.5-1.1 6.5-2.6V5Z" fill="#4F89B4"/><ellipse cx="10" cy="5" rx="6.5" ry="2.6" fill="#86B2D3"/><path d="M3.5 10.2c0 1.5 2.9 2.6 6.5 2.6s6.5-1.1 6.5-2.6" fill="none" stroke="#FBF5EA" stroke-width="1.3" opacity=".75"/></svg>"###,
        "light/debug": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M4 9.5h-2M18 9.5h-2M4.6 14.8 2.8 16M15.4 14.8l1.8 1.2M4.6 5.6 3 4.5M15.4 5.6 17 4.5" stroke="#A95C26" stroke-width="1.6" stroke-linecap="round"/><rect x="5" y="4.5" width="10" height="13" rx="5" fill="#CF7A40"/><path d="M7.5 5.5a2.5 2.5 0 0 1 5 0Z" fill="#A95C26"/><path d="M5.2 10.5h9.6" stroke="#FBF5EA" stroke-width="1.5"/></svg>"###,
        "light/details": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><rect x="2.5" y="3" width="15" height="14" rx="3.6" fill="#96638F"/><rect x="11.5" y="3" width="6" height="14" rx="0" fill="#764C70"/><path d="M5.2 7.5h3.6M5.2 10.5h3.6M5.2 13.5h2" stroke="#FBF5EA" stroke-width="1.5" stroke-linecap="round"/></svg>"###,
        "light/filter": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><rect x="2.5" y="4" width="15" height="2.6" rx="1.3" fill="#6A9E55"/><rect x="5" y="8.7" width="10" height="2.6" rx="1.3" fill="#D0A043"/><rect x="7.5" y="13.4" width="5" height="2.6" rx="1.3" fill="#CF7A40"/></svg>"###,
        "light/find": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><rect x="2.5" y="2" width="11.5" height="14.5" rx="2.8" fill="#96638F"/><path d="M5.3 6h6M5.3 9h3.6" stroke="#FBF5EA" stroke-width="1.5" stroke-linecap="round"/><path d="m15.6 15.6 2.2 2.2" stroke="#764C70" stroke-width="2.4" stroke-linecap="round"/><circle cx="12.9" cy="12.9" r="4.1" fill="#764C70"/><circle cx="12.9" cy="12.9" r="2.5" fill="#FBF5EA" opacity=".7"/></svg>"###,
        "light/flows": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M10 7.2v2.4M4.8 12.4v-1.6a1 1 0 0 1 1-1h8.4a1 1 0 0 1 1 1v1.6" fill="none" stroke="#A95C26" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/><rect x="6.3" y="1.8" width="7.4" height="5.4" rx="1.7" fill="#CF7A40"/><rect x="1.8" y="12.4" width="6" height="5.6" rx="1.7" fill="#D0A043"/><rect x="12.2" y="12.4" width="6" height="5.6" rx="1.7" fill="#6A9E55"/></svg>"###,
        "light/git": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M6 6.5v7M14 8.5c0 3.6-8 2.2-8 5" fill="none" stroke="#96638F" stroke-width="2" stroke-linecap="round"/><circle cx="6" cy="4.6" r="2.6" fill="#96638F"/><circle cx="6" cy="15.4" r="2.6" fill="#764C70"/><circle cx="14" cy="6.6" r="2.6" fill="#CF7A40"/></svg>"###,
        "light/newSession": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><g transform="translate(8.4 11.4) rotate(-32)"><ellipse rx="5.4" ry="7.4" fill="#CF7A40"/><path d="M0 -6.8C2.97 -2.59 -2.97 2.59 0 6.8" fill="none" stroke="#FBF5EA" stroke-width="1.2" stroke-linecap="round"/></g><circle cx="15.2" cy="4.6" r="3.9" fill="#A95C26" stroke="#FBF5EA" stroke-width="1"/><path d="M15.2 2.7v3.8M13.3 4.6h3.8" stroke="#FBF5EA" stroke-width="1.3" stroke-linecap="round"/></svg>"###,
        "light/problems": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><circle cx="10" cy="10" r="7.8" fill="#BE5A51"/><rect x="9.05" y="5.4" width="1.9" height="6" rx=".95" fill="#FBF5EA"/><circle cx="10" cy="13.9" r="1.1" fill="#FBF5EA"/></svg>"###,
        "light/project": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M2 5.6A1.6 1.6 0 0 1 3.6 4h3.9l1.7 1.8h7.2A1.6 1.6 0 0 1 18 7.4V9H2Z" fill="#A77D26"/><rect x="2" y="7.2" width="16" height="9.6" rx="2.2" fill="#D0A043"/><path d="M5 10.6h4.5" stroke="#FBF5EA" stroke-width="1.5" stroke-linecap="round"/></svg>"###,
        "light/review": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M5.2 7v6.2M14.8 13.2V8.4a2.6 2.6 0 0 0-2.6-2.6H9M11.2 3.5 8.9 5.8l2.3 2.3" fill="none" stroke="#6A9E55" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"/><circle cx="5.2" cy="4.6" r="2.5" fill="#6A9E55"/><circle cx="5.2" cy="15.4" r="2.5" fill="#557F44"/><circle cx="14.8" cy="15.4" r="2.5" fill="#6A9E55"/></svg>"###,
        "light/run": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M6 3.9v12.2c0 .8.9 1.3 1.6.8l9.2-6.1c.6-.4.6-1.2 0-1.6L7.6 3.1C6.9 2.6 6 3.1 6 3.9Z" fill="#6A9E55"/></svg>"###,
        "light/search": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="m12.6 12.6 4.2 4.2" stroke="#4F89B4" stroke-width="2.6" stroke-linecap="round"/><circle cx="8.6" cy="8.6" r="5.8" fill="#86B2D3"/><circle cx="8.6" cy="8.6" r="3.4" fill="#FBF5EA" opacity=".55"/></svg>"###,
        "light/settings": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M3 6.5h14M3 13.5h14" stroke="#6E6254" stroke-width="1.8" stroke-linecap="round" opacity=".5"/><circle cx="12.5" cy="6.5" r="2.7" fill="#D0A043"/><circle cx="7.5" cy="13.5" r="2.7" fill="#96638F"/></svg>"###,
        "light/stop": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><rect x="3.5" y="3.5" width="13" height="13" rx="3.6" fill="#BE5A51"/></svg>"###,
        "light/structure": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M4.6 6.4v8.6c0 .5.4.9.9.9H8M4.6 10.4H8" fill="none" stroke="#3A6D95" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"/><rect x="2" y="2.6" width="12" height="3.8" rx="1.9" fill="#4F89B4"/><rect x="7.6" y="8.5" width="10.4" height="3.8" rx="1.9" fill="#86B2D3"/><rect x="7.6" y="14" width="7.6" height="3.8" rx="1.9" fill="#86B2D3"/></svg>"###,
        "light/tasks": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><rect x="2.5" y="2.5" width="15" height="15" rx="4.5" fill="#6A9E55"/><path d="m6.3 10.2 2.5 2.4 4.9-5.3" fill="none" stroke="#FBF5EA" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg>"###,
        "light/terminal": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><rect x="2" y="3.5" width="16" height="13" rx="3.4" fill="#4F89B4"/><path d="m5.6 8 2.3 2-2.3 2M10.2 12.3h3.8" fill="none" stroke="#FBF5EA" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/></svg>"###,
        "light/tests": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M7.9 3.5v4.1L3.5 15c-.7 1.1.1 2.6 1.4 2.6h10.2c1.3 0 2.1-1.5 1.4-2.6l-4.4-7.4V3.5Z" fill="#D0A043"/><path d="M5.3 12h9.4l1.8 3c.7 1.1-.1 2.6-1.4 2.6H4.9c-1.3 0-2.1-1.5-1.4-2.6Z" fill="#A77D26"/><rect x="6.6" y="2" width="6.8" height="2.3" rx="1.15" fill="#A77D26"/><circle cx="8.6" cy="14.9" r="1.1" fill="#FBF5EA"/><circle cx="11.8" cy="15.6" r=".75" fill="#FBF5EA"/></svg>"###,
        "light/workflows": ###"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20"><path d="M11.4 15.8h3.2a1.6 1.6 0 0 0 1.6-1.6V5.8a1.6 1.6 0 0 0-1.6-1.6h-2.4M13.8 2.4l-1.8 1.8 1.8 1.8" fill="none" stroke="#A95C26" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/><rect x="1.8" y="2" width="9.2" height="4.4" rx="2.2" fill="#96638F"/><rect x="1.8" y="7.8" width="9.2" height="4.4" rx="2.2" fill="#D0A043"/><rect x="1.8" y="13.6" width="9.2" height="4.4" rx="2.2" fill="#6A9E55"/></svg>"###,
    ]
    // END enamel tool icons
}
