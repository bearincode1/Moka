import Foundation

/// The built-in themes: IDEm Dark/Light (PhpStorm New UI), their Islands variants, Catppuccin, Dracula, Monokai and Cyberpunk Neon.
/// Chrome colours come from `ChromeTheme.dark/.light`; editor and token colours mirror
/// `EditorTheme.darcula/.light` (MokaEditor), which a test keeps in sync.
public enum BuiltInThemes {
    public static let darkID = "phpstorm-dark"
    public static let lightID = "phpstorm-light"

    public static func defaultID(dark: Bool) -> String { dark ? darkID : lightID }

    private static let desktopStyle: ThemeStyle = {
        var style = ThemeStyle()
        style.material = "sidebar"
        style.chromeOpacity = 0.6
        return style
    }()

    public static let phpstormDark = Theme(
        id: darkID, name: "IDEm Dark", isDark: true,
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
            "heading": "#56A8F5", "link": "#548AF7", "plain": "#BCBEC4"], style: desktopStyle)

    public static let phpstormLight = Theme(
        id: lightID, name: "IDEm Light", isDark: false,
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
            "heading": "#0033B3", "link": "#2A5DB0", "plain": "#080808"], style: desktopStyle)

    public static let islandsDark = withIslands(phpstormDark, id: "islands-dark", name: "IDEm Islands Dark")
    public static let islandsLight = withIslands(phpstormLight, id: "islands-light", name: "IDEm Islands Light")

    private static func withIslands(_ t: Theme, id: String, name: String) -> Theme {
        var o = t; o.id = id; o.name = name; o.style.islands = true
        return o
    }

    private static let catppuccinSource = "Catppuccin (MIT) — github.com/catppuccin"

    /// Builds a Catppuccin flavour from its palette using the shared role mapping.
    private static func catppuccin(id: String, name: String, isDark: Bool, p: [String: String], currentLine: String) -> Theme {
        func c(_ k: String) -> String { p[k]! }
        return Theme(
            id: id, name: name, isDark: isDark,
            chrome: ["panel": c("mantle"), "editor": c("base"), "border": c("crust"), "hover": c("surface0"),
                     "selected": c("surface1"), "treeSelection": c("surface1"), "accent": c("mauve"),
                     "text": c("text"), "secondaryText": c("subtext0")],
            editor: ["background": c("base"), "foreground": c("text"), "currentLine": currentLine, "selection": c("surface2"),
                     "gutterText": c("overlay0"), "gutterCurrentText": c("subtext0"), "errorColor": c("red"),
                     "warningColor": c("yellow"), "infoColor": c("blue"), "addedColor": c("green"),
                     "modifiedColor": c("blue"), "deletedColor": c("red")],
            tokens: ["keyword": c("mauve"), "type": c("yellow"), "function": c("blue"), "variable": c("text"),
                     "string": c("green"), "number": c("peach"), "comment": c("overlay2"), "operator": c("sky"),
                     "tag": c("blue"), "attribute": c("yellow"), "punctuation": c("overlay2"), "constant": c("peach"),
                     "annotation": c("yellow"), "escape": c("pink"), "heading": c("red"), "link": c("lavender"),
                     "plain": c("text")],
            source: catppuccinSource)
    }

    public static let catppuccinMocha = catppuccin(
        id: "catppuccin-mocha", name: "Catppuccin Mocha", isDark: true,
        p: ["base": "#1E1E2E", "mantle": "#181825", "crust": "#11111B", "surface0": "#313244", "surface1": "#45475A",
            "surface2": "#585B70", "overlay0": "#6C7086", "overlay1": "#7F849C", "overlay2": "#9399B2", "subtext0": "#A6ADC8",
            "text": "#CDD6F4", "lavender": "#B4BEFE", "blue": "#89B4FA", "sapphire": "#74C7EC", "sky": "#89DCEB",
            "teal": "#94E2D5", "green": "#A6E3A1", "yellow": "#F9E2AF", "peach": "#FAB387", "red": "#F38BA8",
            "mauve": "#CBA6F7", "pink": "#F5C2E7"],
        currentLine: "#252537")

    public static let catppuccinLatte = catppuccin(
        id: "catppuccin-latte", name: "Catppuccin Latte", isDark: false,
        p: ["base": "#EFF1F5", "mantle": "#E6E9EF", "crust": "#DCE0E8", "surface0": "#CCD0DA", "surface1": "#BCC0CC",
            "surface2": "#ACB0BE", "overlay0": "#9CA0B0", "overlay1": "#8C8FA1", "overlay2": "#7C7F93", "subtext0": "#6C6F85",
            "text": "#4C4F69", "lavender": "#7287FD", "blue": "#1E66F5", "sapphire": "#209FB5", "sky": "#04A5E5",
            "teal": "#179299", "green": "#40A02B", "yellow": "#DF8E1D", "peach": "#FE640B", "red": "#D20F39",
            "mauve": "#8839EF", "pink": "#EA76CB"],
        currentLine: "#E6E9EF")

    public static let dracula = Theme(
        id: "dracula", name: "Dracula", isDark: true,
        chrome: ["panel": "#21222C", "editor": "#282A36", "border": "#191A21", "hover": "#343746", "selected": "#44475A",
                 "treeSelection": "#44475A", "accent": "#BD93F9", "text": "#F8F8F2", "secondaryText": "#6272A4"],
        editor: ["background": "#282A36", "foreground": "#F8F8F2", "currentLine": "#44475A", "selection": "#44475A"],
        tokens: ["keyword": "#FF79C6", "type": "#8BE9FD", "function": "#50FA7B", "variable": "#F8F8F2", "string": "#F1FA8C",
                 "number": "#BD93F9", "comment": "#6272A4", "operator": "#FF79C6", "tag": "#FF79C6", "attribute": "#50FA7B",
                 "punctuation": "#F8F8F2", "constant": "#BD93F9", "annotation": "#50FA7B", "escape": "#FF79C6",
                 "heading": "#BD93F9", "link": "#8BE9FD", "plain": "#F8F8F2"],
        source: "Dracula (MIT) — draculatheme.com")

    public static let monokaiClassic = Theme(
        id: "monokai-classic", name: "Monokai (classic)", isDark: true,
        chrome: ["panel": "#1E1F1C", "editor": "#272822", "border": "#171814", "hover": "#3E3D32", "selected": "#49483E",
                 "treeSelection": "#49483E", "accent": "#A6E22E", "text": "#F8F8F2", "secondaryText": "#90908A"],
        editor: ["background": "#272822", "foreground": "#F8F8F2", "currentLine": "#3E3D32", "selection": "#49483E"],
        tokens: ["keyword": "#F92672", "type": "#66D9EF", "function": "#A6E22E", "variable": "#F8F8F2", "string": "#E6DB74",
                 "number": "#AE81FF", "comment": "#75715E", "operator": "#F92672", "tag": "#F92672", "attribute": "#A6E22E",
                 "punctuation": "#F8F8F2", "constant": "#AE81FF", "annotation": "#FD971F", "escape": "#AE81FF",
                 "heading": "#A6E22E", "link": "#66D9EF", "plain": "#F8F8F2"],
        source: "IDEm's own take on the classic Monokai palette (not Monokai Pro, which is commercial)")

    public static let cyberpunkNeon: Theme = {
        var style = ThemeStyle()
        style.islands = true; style.material = "underWindow"; style.chromeOpacity = 0.92; style.windowBackground = "#07051A"
        return Theme(
            id: "cyberpunk-neon", name: "Cyberpunk Neon", isDark: true,
            chrome: ["panel": "#120F2B", "editor": "#0D0B1F", "border": "#2A1F5C", "hover": "#1E1845", "selected": "#2A2260",
                     "treeSelection": "#3A1F5C", "accent": "#FF2A6D", "text": "#ECE8FF", "secondaryText": "#8A83B8"],
            editor: ["background": "#0D0B1F", "foreground": "#ECE8FF", "currentLine": "#17123A", "selection": "#3A2A7A",
                     "gutterText": "#4A437A", "gutterCurrentText": "#B8B0E8", "errorColor": "#FF3864", "warningColor": "#FFD319",
                     "infoColor": "#01CDFE", "addedColor": "#05FFA1", "modifiedColor": "#01CDFE", "deletedColor": "#FF3864"],
            tokens: ["keyword": "#FF2A6D", "type": "#B967FF", "function": "#01CDFE", "variable": "#ECE8FF", "string": "#05FFA1",
                     "number": "#FFD319", "comment": "#6F68A8", "operator": "#FF7EDB", "tag": "#01CDFE", "attribute": "#B967FF",
                     "punctuation": "#A79FE0", "constant": "#FFD319", "annotation": "#FF7EDB", "escape": "#FF2A6D",
                     "heading": "#01CDFE", "link": "#05D9E8", "plain": "#ECE8FF"],
            style: style, source: roastSource)
    }()

    public static let roastSource = "IDEm original"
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

    public static let all: [Theme] = [phpstormDark, phpstormLight, islandsDark, islandsLight, catppuccinMocha, catppuccinLatte,
                                      dracula, monokaiClassic, cyberpunkNeon, lightRoast, darkRoast]
}

public extension Theme {
    static var builtIns: [Theme] { BuiltInThemes.all }
}
