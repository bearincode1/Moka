import Foundation

/// The built-in themes. Folio II is one design for all of them: the same layout, type, icons, artwork and geometry
/// (`folioStyle`), with only the colours changing. Light and Dark Roast are the approved pair; Tundra, Terracotta and
/// Moka Glass Dark/Light are colour variations of it. The values come from the Folio II hand-off
/// (docs/superpowers/mockups/folio-ii/themes/*.json and palettes.json); `document`, `action`, `actionText` and `wash`
/// carry the palette roles the chrome keys had no slot for. The Glass pair stays the base that completes partial
/// themes and the fallback for unknown ids.
public enum BuiltInThemes {
    public static let darkID = "moka-glass-dark"
    public static let lightID = "moka-glass-light"

    public static func defaultID(dark: Bool) -> String { dark ? darkID : lightID }

    public static let roastSource = "Moka original"
    public static let lightRoastID = "light-roast"
    public static let darkRoastID = "dark-roast"

    /// Folio II geometry, shared by every built-in theme: matte islands (17 pt radius, 9 pt gaps) over a solid frame.
    public static func folioStyle(frame: String) -> ThemeStyle {
        var style = ThemeStyle()
        style.islands = true
        style.cornerRadius = 17
        style.gap = 9
        style.windowBackground = frame
        style.distinctToolWindowBackground = true
        style.material = "none"
        style.chromeOpacity = 1
        style.editorOpacity = 1
        return style
    }

    public static let darkRoast = Theme(
        id: darkRoastID, name: "Dark Roast", isDark: true,
        chrome: [
            "panel": "#211E1B", "editor": "#25211F", "text": "#F6EEDE", "secondaryText": "#C9BFB1",
            "mutedText": "#AB9E92", "accent": "#FF9272", "meadow": "#76CFA3", "marigold": "#E5B68F",
            "tangerine": "#FFCC83", "poppy": "#FA9180", "plum": "#F08D73", "lagoon": "#84C4C0",
            "composer": "#25211F", "rim": "#F6EEDE26", "fill": "#F6EEDE0A", "border": "#F6EEDE26",
            "hover": "#F6EEDE0A", "selected": "#FF927224", "treeSelection": "#FF927224", "document": "#2C2724",
            "action": "#E97D5E", "actionText": "#251715", "wash": "#E89B4024"],
        editor: [
            "background": "#25211F", "foreground": "#F6EEDE", "gutterBackground": "#25211F",
            "gutterText": "#AB9E92", "gutterCurrentText": "#C9BFB1", "errorColor": "#FA9180",
            "warningColor": "#FFCC83", "infoColor": "#84C4C0", "addedColor": "#76CFA3",
            "modifiedColor": "#84C4C0", "deletedColor": "#FA9180", "currentLine": "#FF927224",
            "selection": "#FF927252"],
        tokens: [
            "keyword": "#F08D73", "type": "#F6EEDE", "function": "#84C4C0", "variable": "#F6EEDE",
            "string": "#76CFA3", "number": "#E5B68F", "comment": "#AB9E92", "operator": "#F6EEDE",
            "tag": "#F08D73", "attribute": "#84C4C0", "punctuation": "#F6EEDE", "constant": "#E5B68F",
            "annotation": "#84C4C0", "escape": "#FF9272", "heading": "#FF9272", "link": "#84C4C0",
            "plain": "#F6EEDE"],
        style: folioStyle(frame: "#0A0807"), source: roastSource)

    public static let lightRoast = Theme(
        id: lightRoastID, name: "Light Roast", isDark: false,
        chrome: [
            "panel": "#F6F1E7", "editor": "#FFFCF4", "text": "#2A2520", "secondaryText": "#655E54",
            "mutedText": "#797065", "accent": "#AC3821", "meadow": "#278561", "marigold": "#8C561C",
            "tangerine": "#99540E", "poppy": "#BA5147", "plum": "#A03E30", "lagoon": "#2E6866",
            "composer": "#FFFCF4", "rim": "#2A25201F", "fill": "#2A25200A", "border": "#2A25201F",
            "hover": "#2A25200A", "selected": "#AC38211A", "treeSelection": "#AC38211A", "document": "#FFFEF9",
            "action": "#B13720", "actionText": "#FFFFFF", "wash": "#FFF1D9"],
        editor: [
            "background": "#FFFCF4", "foreground": "#2A2520", "gutterBackground": "#FFFCF4",
            "gutterText": "#797065", "gutterCurrentText": "#655E54", "errorColor": "#BA5147",
            "warningColor": "#99540E", "infoColor": "#2E6866", "addedColor": "#278561",
            "modifiedColor": "#2E6866", "deletedColor": "#BA5147", "currentLine": "#AC38211A",
            "selection": "#AC382133"],
        tokens: [
            "keyword": "#A03E30", "type": "#2A2520", "function": "#2E6866", "variable": "#2A2520",
            "string": "#278561", "number": "#8C561C", "comment": "#797065", "operator": "#2A2520",
            "tag": "#A03E30", "attribute": "#2E6866", "punctuation": "#2A2520", "constant": "#8C561C",
            "annotation": "#2E6866", "escape": "#AC3821", "heading": "#AC3821", "link": "#2E6866",
            "plain": "#2A2520"],
        style: folioStyle(frame: "#E6DCCD"), source: roastSource)

    public static let tundra = Theme(
        id: "tundra", name: "Tundra", isDark: true,
        chrome: [
            "panel": "#1D2023", "editor": "#222529", "text": "#EEECE4", "secondaryText": "#BFC3CA",
            "mutedText": "#A1AAB7", "accent": "#A0BFDA", "meadow": "#76CFA3", "marigold": "#E5B68F",
            "tangerine": "#FFCC83", "poppy": "#FA9180", "plum": "#E8A38E", "lagoon": "#90C7D3",
            "composer": "#222529", "rim": "#EEECE426", "fill": "#EEECE40A", "border": "#EEECE426",
            "hover": "#EEECE40A", "selected": "#A0BFDA24", "treeSelection": "#A0BFDA24", "document": "#2A2D31",
            "action": "#92B6DA", "actionText": "#251715", "wash": "#E89B4024"],
        editor: [
            "background": "#222529", "foreground": "#EEECE4", "gutterBackground": "#222529",
            "gutterText": "#A1AAB7", "gutterCurrentText": "#BFC3CA", "errorColor": "#FA9180",
            "warningColor": "#FFCC83", "infoColor": "#90C7D3", "addedColor": "#76CFA3",
            "modifiedColor": "#90C7D3", "deletedColor": "#FA9180", "currentLine": "#A0BFDA24",
            "selection": "#A0BFDA52"],
        tokens: [
            "keyword": "#E8A38E", "type": "#EEECE4", "function": "#90C7D3", "variable": "#EEECE4",
            "string": "#76CFA3", "number": "#E5B68F", "comment": "#A1AAB7", "operator": "#EEECE4",
            "tag": "#E8A38E", "attribute": "#90C7D3", "punctuation": "#EEECE4", "constant": "#E5B68F",
            "annotation": "#90C7D3", "escape": "#A0BFDA", "heading": "#A0BFDA", "link": "#90C7D3",
            "plain": "#EEECE4"],
        style: folioStyle(frame: "#090B0F"), source: roastSource)

    public static let terracotta = Theme(
        id: "terracotta", name: "Terracotta", isDark: false,
        chrome: [
            "panel": "#F6EDE4", "editor": "#FFF9F2", "text": "#34261F", "secondaryText": "#695B50",
            "mutedText": "#796958", "accent": "#994923", "meadow": "#278561", "marigold": "#8C561C",
            "tangerine": "#99540E", "poppy": "#BA5147", "plum": "#924327", "lagoon": "#466359",
            "composer": "#FFF9F2", "rim": "#34261F1F", "fill": "#34261F0A", "border": "#34261F1F",
            "hover": "#34261F0A", "selected": "#9949231A", "treeSelection": "#9949231A", "document": "#FFFCF6",
            "action": "#9C4924", "actionText": "#FFFFFF", "wash": "#FFF1D9"],
        editor: [
            "background": "#FFF9F2", "foreground": "#34261F", "gutterBackground": "#FFF9F2",
            "gutterText": "#796958", "gutterCurrentText": "#695B50", "errorColor": "#BA5147",
            "warningColor": "#99540E", "infoColor": "#466359", "addedColor": "#278561",
            "modifiedColor": "#466359", "deletedColor": "#BA5147", "currentLine": "#9949231A",
            "selection": "#99492333"],
        tokens: [
            "keyword": "#924327", "type": "#34261F", "function": "#466359", "variable": "#34261F",
            "string": "#278561", "number": "#8C561C", "comment": "#796958", "operator": "#34261F",
            "tag": "#924327", "attribute": "#466359", "punctuation": "#34261F", "constant": "#8C561C",
            "annotation": "#466359", "escape": "#994923", "heading": "#994923", "link": "#466359",
            "plain": "#34261F"],
        style: folioStyle(frame: "#E6D7C8"), source: roastSource)

    public static let glassDark = Theme(
        id: darkID, name: "Moka Glass Dark", isDark: true,
        chrome: [
            "panel": "#20211F", "editor": "#242624", "text": "#F0EEE3", "secondaryText": "#BEC6BE",
            "mutedText": "#9EAFA8", "accent": "#9ECFC0", "meadow": "#76CFA3", "marigold": "#E5B68F",
            "tangerine": "#FFCC83", "poppy": "#FA9180", "plum": "#E8A18A", "lagoon": "#90C7C6",
            "composer": "#242624", "rim": "#F0EEE326", "fill": "#F0EEE30A", "border": "#F0EEE326",
            "hover": "#F0EEE30A", "selected": "#9ECFC024", "treeSelection": "#9ECFC024", "document": "#2B2D2A",
            "action": "#91C8B7", "actionText": "#251715", "wash": "#E89B4024"],
        editor: [
            "background": "#242624", "foreground": "#F0EEE3", "gutterBackground": "#242624",
            "gutterText": "#9EAFA8", "gutterCurrentText": "#BEC6BE", "errorColor": "#FA9180",
            "warningColor": "#FFCC83", "infoColor": "#90C7C6", "addedColor": "#76CFA3",
            "modifiedColor": "#90C7C6", "deletedColor": "#FA9180", "currentLine": "#9ECFC024",
            "selection": "#9ECFC052"],
        tokens: [
            "keyword": "#E8A18A", "type": "#F0EEE3", "function": "#90C7C6", "variable": "#F0EEE3",
            "string": "#76CFA3", "number": "#E5B68F", "comment": "#9EAFA8", "operator": "#F0EEE3",
            "tag": "#E8A18A", "attribute": "#90C7C6", "punctuation": "#F0EEE3", "constant": "#E5B68F",
            "annotation": "#90C7C6", "escape": "#9ECFC0", "heading": "#9ECFC0", "link": "#90C7C6",
            "plain": "#F0EEE3"],
        style: folioStyle(frame: "#0B0D0C"), source: nil)

    public static let glassLight = Theme(
        id: lightID, name: "Moka Glass Light", isDark: false,
        chrome: [
            "panel": "#F0F1ED", "editor": "#FBFCF8", "text": "#272B28", "secondaryText": "#545E5A",
            "mutedText": "#686F6B", "accent": "#33645F", "meadow": "#278561", "marigold": "#8C561C",
            "tangerine": "#99540E", "poppy": "#BA5147", "plum": "#8C5042", "lagoon": "#37656E",
            "composer": "#FBFCF8", "rim": "#272B281F", "fill": "#272B280A", "border": "#272B281F",
            "hover": "#272B280A", "selected": "#33645F1A", "treeSelection": "#33645F1A", "document": "#FEFFFC",
            "action": "#32605D", "actionText": "#FFFFFF", "wash": "#FFF1D9"],
        editor: [
            "background": "#FBFCF8", "foreground": "#272B28", "gutterBackground": "#FBFCF8",
            "gutterText": "#686F6B", "gutterCurrentText": "#545E5A", "errorColor": "#BA5147",
            "warningColor": "#99540E", "infoColor": "#37656E", "addedColor": "#278561",
            "modifiedColor": "#37656E", "deletedColor": "#BA5147", "currentLine": "#33645F1A",
            "selection": "#33645F33"],
        tokens: [
            "keyword": "#8C5042", "type": "#272B28", "function": "#37656E", "variable": "#272B28",
            "string": "#278561", "number": "#8C561C", "comment": "#686F6B", "operator": "#272B28",
            "tag": "#8C5042", "attribute": "#37656E", "punctuation": "#272B28", "constant": "#8C561C",
            "annotation": "#37656E", "escape": "#33645F", "heading": "#33645F", "link": "#37656E",
            "plain": "#272B28"],
        style: folioStyle(frame: "#DADDD8"), source: nil)

    public static let all: [Theme] = [darkRoast, lightRoast, tundra, terracotta, glassDark, glassLight]
}

public extension Theme {
    static var builtIns: [Theme] { BuiltInThemes.all }
}
