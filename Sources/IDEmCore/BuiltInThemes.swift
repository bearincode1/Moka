import Foundation

/// The built-in themes: PhpStorm New UI Dark and Light.
/// Chrome colours come from `ChromeTheme.dark/.light`; editor and token colours mirror
/// `EditorTheme.darcula/.light` (IDEmEditor), which a test keeps in sync.
public enum BuiltInThemes {
    public static let darkID = "phpstorm-dark"
    public static let lightID = "phpstorm-light"

    public static func defaultID(dark: Bool) -> String { dark ? darkID : lightID }

    public static let phpstormDark = Theme(
        id: darkID, name: "PhpStorm Dark", isDark: true,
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
            "heading": "#56A8F5", "link": "#548AF7", "plain": "#BCBEC4"])

    public static let phpstormLight = Theme(
        id: lightID, name: "PhpStorm Light", isDark: false,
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
            "heading": "#0033B3", "link": "#2A5DB0", "plain": "#080808"])

    public static let all: [Theme] = [phpstormLight, phpstormDark]
}
