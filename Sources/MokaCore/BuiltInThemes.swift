import Foundation

/// The built-in themes: Dark and Light Roast, Tundra, Terracotta, and Moka Glass Dark/Light (the PhpStorm New UI
/// colours as islands over a translucent window). The Glass pair is the default and the base that completes
/// partial themes: its chrome colours come from `ChromeTheme.dark/.light`, its editor and token colours mirror
/// `EditorTheme.darcula/.light` (MokaEditor), which a test keeps in sync.
public enum BuiltInThemes {
    public static let darkID = "moka-glass-dark"
    public static let lightID = "moka-glass-light"

    public static func defaultID(dark: Bool) -> String { dark ? darkID : lightID }

    private static let glassStyle: ThemeStyle = {
        var style = ThemeStyle()
        style.islands = true; style.cornerRadius = 12; style.gap = 6
        style.material = "underWindow"; style.chromeOpacity = 0.72; style.editorOpacity = 0.94
        return style
    }()

    public static let glassDark = Theme(
        id: darkID, name: "Moka Glass Dark", isDark: true,
        chrome: ChromeTheme.dark.dictionary,
        editor: [
            "background": "#1E1F22", "foreground": "#BCBEC4", "gutterBackground": "#1E1F22", "gutterText": "#4B5059",
            "gutterCurrentText": "#A1A3AB", "currentLine": "#26282E", "selection": "#214283",
            "errorColor": "#F75464", "warningColor": "#F2C55C", "infoColor": "#548AF7",
            "addedColor": "#549159", "modifiedColor": "#375FAD", "deletedColor": "#868A91"],
        tokens: [
            "keyword": "#CF8E6D", "type": "#BCBEC4", "function": "#56A8F5", "variable": "#C77DBB", "string": "#6AAB73",
            "number": "#2AACB8", "comment": "#7A7E85", "operator": "#BCBEC4", "tag": "#D5B778", "attribute": "#BABABA",
            "punctuation": "#BCBEC4", "constant": "#C77DBB", "annotation": "#B3AE60", "escape": "#CF8E6D",
            "heading": "#56A8F5", "link": "#548AF7", "plain": "#BCBEC4"], style: glassStyle)

    public static let glassLight = Theme(
        id: lightID, name: "Moka Glass Light", isDark: false,
        chrome: ChromeTheme.light.dictionary,
        editor: [
            "background": "#FFFFFF", "foreground": "#080808", "gutterBackground": "#FFFFFF", "gutterText": "#AEB3C2",
            "gutterCurrentText": "#767A8A", "currentLine": "#F5F8FE", "selection": "#A6D2FF",
            "errorColor": "#E55765", "warningColor": "#C29E4A", "infoColor": "#3574F0",
            "addedColor": "#C9DEC1", "modifiedColor": "#C3D6E8", "deletedColor": "#C8CCD5"],
        tokens: [
            "keyword": "#0033B3", "type": "#080808", "function": "#00627A", "variable": "#871094", "string": "#067D17",
            "number": "#1750EB", "comment": "#8C8C8C", "operator": "#080808", "tag": "#0033B3", "attribute": "#174AD4",
            "punctuation": "#080808", "constant": "#871094", "annotation": "#9E880D", "escape": "#0037A6",
            "heading": "#0033B3", "link": "#2A5DB0", "plain": "#080808"], style: glassStyle)

    public static let roastSource = "Moka original"
    public static let lightRoastID = "light-roast"
    public static let darkRoastID = "dark-roast"

    private static func roast(id: String, name: String, isDark d: Bool) -> Theme {
        func v(_ dark: String, _ light: String) -> String { d ? dark : light }
        let meadow = v("#94BC80", "#4A7A3A"), marigold = v("#D7B670", "#8C6A1E"), tangerine = v("#DDA078", "#A65A26")
        let poppy = v("#D88E84", "#A2443C"), plum = v("#C29BBB", "#7E4B78"), lagoon = v("#88B5D6", "#33668F")
        let text = v("#EDE5D8", "#2A231D"), secondary = v("#ADA192", "#5F554A"), muted = v("#9A8E80", "#76695C")
        var style = ThemeStyle()
        style.islands = true; style.cornerRadius = 22; style.gap = 8; style.material = "none"
        style.chromeOpacity = d ? 0.55 : 0.58; style.editorOpacity = d ? 0.82 : 0.86
        style.windowBackground = v("#171411", "#ECE2D4")
        let selected = v("#FFF0DC12", "#FFFFFFB3")
        return Theme(
            id: id, name: name, isDark: d,
            chrome: ["panel": v("#2B2621", "#FDFBF7"), "editor": v("#2C2722", "#FFFDF9"), "border": v("#2B2621", "#E4D9C6"),
                     "hover": v("#FFF0DC0F", "#5A3C1E0E"), "selected": selected, "treeSelection": selected,
                     "accent": plum, "text": text, "secondaryText": secondary,
                     "meadow": meadow, "marigold": marigold, "tangerine": tangerine, "poppy": poppy, "plum": plum,
                     "lagoon": lagoon, "rim": v("#FFEED712", "#5A3C1E17"), "fill": v("#FFF0DC0F", "#5A3C1E0E"),
                     "mutedText": muted, "composer": v("#1F1B17", "#FFFDF9")],
            editor: ["background": v("#2C2722", "#FFFDF9"), "foreground": text, "currentLine": v("#FFF0DC0F", "#5A3C1E0E"),
                     "selection": v("#C29BBB40", "#7E4B7830"), "gutterText": muted, "gutterCurrentText": secondary,
                     "errorColor": poppy, "warningColor": marigold, "infoColor": lagoon,
                     "addedColor": meadow, "modifiedColor": lagoon, "deletedColor": poppy],
            tokens: ["keyword": plum, "type": marigold, "function": lagoon, "variable": text, "string": meadow,
                     "number": tangerine, "comment": muted, "operator": secondary, "tag": poppy, "attribute": marigold,
                     "punctuation": secondary, "constant": tangerine, "annotation": marigold, "escape": poppy,
                     "heading": lagoon, "link": lagoon, "plain": text],
            style: style, source: roastSource)
    }

    public static let lightRoast = roast(id: lightRoastID, name: "Light Roast", isDark: false)
    public static let darkRoast = roast(id: darkRoastID, name: "Dark Roast", isDark: true)

    /// Cool slate dark theme modelled on Rex's "Midnight Tundra".
    public static let tundra: Theme = {
        var style = ThemeStyle()
        style.islands = true; style.cornerRadius = 14; style.gap = 6; style.windowBackground = "#080C11"
        let text = "#C9D4DE", secondary = "#8894A0", muted = "#65717D"
        return Theme(
            id: "tundra", name: "Tundra", isDark: true,
            chrome: ["panel": "#1B2229", "editor": "#1C232A", "border": "#2D353D", "hover": "#C9D4DE0B", "selected": "#C9D4DE18",
                     "treeSelection": "#C9D4DE18", "accent": "#8FB8D8", "text": text, "secondaryText": secondary,
                     "meadow": "#7FB88A", "marigold": "#D8B174", "tangerine": "#E0A27E", "poppy": "#D9707C", "plum": "#A58CC7",
                     "lagoon": "#6DA3CF", "rim": "#C9D4DE16", "fill": "#C9D4DE0D", "mutedText": muted, "composer": "#0E141B"],
            editor: ["background": "#1C232A", "foreground": text, "currentLine": "#C9D4DE0B", "selection": "#24384A",
                     "gutterText": "#4F6272", "gutterCurrentText": secondary, "errorColor": "#D9707C", "warningColor": "#D8B174",
                     "infoColor": "#6DA3CF", "addedColor": "#7FB88A", "modifiedColor": "#6DA3CF", "deletedColor": "#D9707C"],
            tokens: ["keyword": "#A58CC7", "type": "#D8B174", "function": "#8ABDE4", "variable": text, "string": "#99CFA3",
                     "number": "#E8C88F", "comment": muted, "operator": "#8CCED0", "tag": "#E88A95", "attribute": "#D8B174",
                     "punctuation": secondary, "constant": "#E8C88F", "annotation": "#BDA6DD", "escape": "#6FB5B8",
                     "heading": "#8ABDE4", "link": "#6DA3CF", "plain": text],
            style: style, source: roastSource)
    }()

    /// Warm clay light theme modelled on Rex's "Terracotta Noon".
    public static let terracotta: Theme = {
        var style = ThemeStyle()
        style.islands = true; style.cornerRadius = 14; style.gap = 6; style.windowBackground = "#E7DAD1"
        let text = "#4A382C", secondary = "#766559", muted = "#918276"
        return Theme(
            id: "terracotta", name: "Terracotta", isDark: false,
            chrome: ["panel": "#F9EFE6", "editor": "#FBF5F0", "border": "#E3D6CA", "hover": "#4A382C0C", "selected": "#4A382C17",
                     "treeSelection": "#4A382C17", "accent": "#AA4A26", "text": text, "secondaryText": secondary,
                     "meadow": "#497125", "marigold": "#896000", "tangerine": "#BE5834", "poppy": "#B24226", "plum": "#9D5680",
                     "lagoon": "#426A98", "rim": "#4A382C1F", "fill": "#4A382C0C", "mutedText": muted, "composer": "#FEFAF5"],
            editor: ["background": "#FBF5F0", "foreground": text, "currentLine": "#4A382C0A", "selection": "#F0D4B8",
                     "gutterText": "#B5A698", "gutterCurrentText": secondary, "errorColor": "#B24226", "warningColor": "#A97A16",
                     "infoColor": "#47709F", "addedColor": "#5F8A3A", "modifiedColor": "#47709F", "deletedColor": "#BD4A2D"],
            tokens: ["keyword": "#9D5680", "type": "#896000", "function": "#426A98", "variable": text, "string": "#497125",
                     "number": "#BD4A2D", "comment": muted, "operator": "#3E8570", "tag": "#BD4A2D", "attribute": "#896000",
                     "punctuation": secondary, "constant": "#BD4A2D", "annotation": "#9D5680", "escape": "#3E8570",
                     "heading": "#426A98", "link": "#426A98", "plain": text],
            style: style, source: roastSource)
    }()

    public static let all: [Theme] = [darkRoast, lightRoast, tundra, terracotta, glassDark, glassLight]
}

public extension Theme {
    static var builtIns: [Theme] { BuiltInThemes.all }
}
