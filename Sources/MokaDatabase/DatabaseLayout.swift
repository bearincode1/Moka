import Foundation

/// Sizes the user chose in the database views, remembered for the next time.
@MainActor
enum DatabaseLayout {
    /// Tests use a suite of their own.
    static var defaults = UserDefaults.standard

    private static func number(_ key: String, _ fallback: CGFloat, _ range: ClosedRange<CGFloat>) -> CGFloat {
        guard let v = defaults.object(forKey: key) as? Double else { return fallback }
        return min(max(CGFloat(v), range.lowerBound), range.upperBound)
    }

    /// The connections tree's width beside the consoles; nil until the user sets one.
    static var treeWidth: CGFloat? {
        get { defaults.object(forKey: "MokaDatabaseTreeWidth") == nil ? nil : number("MokaDatabaseTreeWidth", 240, 120...1200) }
        set { defaults.set(newValue.map(Double.init), forKey: "MokaDatabaseTreeWidth") }
    }
    /// The tree's share of the height when it is above the consoles (a narrow dock).
    static var treeShare: CGFloat {
        get { number("MokaDatabaseTreeShare", 0.38, 0.05...0.95) }
        set { defaults.set(Double(newValue), forKey: "MokaDatabaseTreeShare") }
    }
    /// The width of the SQL assistant in a database window.
    static var assistantWidth: CGFloat {
        get { number("MokaDatabaseAssistantWidth", 360, 200...1600) }
        set { defaults.set(Double(newValue), forKey: "MokaDatabaseAssistantWidth") }
    }

    /// The editor's share of a console's height; the results take the rest.
    static var editorShare: CGFloat {
        get { number("MokaDatabaseEditorShare", 0.4, 0.05...0.95) }
        set { defaults.set(Double(newValue), forKey: "MokaDatabaseEditorShare") }
    }
    /// The width of the value editor beside the results.
    static var valueWidth: CGFloat {
        get { number("MokaDatabaseValueWidth", 320, 160...2000) }
        set { defaults.set(Double(newValue), forKey: "MokaDatabaseValueWidth") }
    }
    /// How many rows the table view loads at a time.
    static var pageSize: Int {
        get { let n = defaults.integer(forKey: "MokaDatabasePageSize"); return TableDataView.pageSizes.contains(n) ? n : 500 }
        set { defaults.set(newValue, forKey: "MokaDatabasePageSize") }
    }
    static var valueShown: Bool {
        get { defaults.bool(forKey: "MokaDatabaseValueShown") }
        set { defaults.set(newValue, forKey: "MokaDatabaseValueShown") }
    }

    // MARK: Columns

    private struct SavedColumns: Codable { var keys: [String] = []; var layouts: [String: ColumnLayout] = [:] }
    private static let columnsKey = "MokaDatabaseColumns"
    /// Read once; the defaults are only written after that.
    private static var savedColumns: (defaults: UserDefaults, value: SavedColumns)?

    private static var columns: SavedColumns {
        if let savedColumns, savedColumns.defaults === defaults { return savedColumns.value }
        let v = defaults.data(forKey: columnsKey).flatMap { try? JSONDecoder().decode(SavedColumns.self, from: $0) } ?? SavedColumns()
        savedColumns = (defaults, v)
        return v
    }

    /// How the user arranged the columns of the results `key` names.
    static func columnLayout(_ key: String) -> ColumnLayout { columns.layouts[key] ?? ColumnLayout() }

    /// Keeps the last 200 arrangements.
    static func setColumnLayout(_ layout: ColumnLayout, for key: String) {
        var c = columns
        c.keys.removeAll { $0 == key }
        c.layouts[key] = nil
        if !layout.isDefault { c.keys.append(key); c.layouts[key] = layout }
        while c.keys.count > 200 { c.layouts[c.keys.removeFirst()] = nil }
        savedColumns = (defaults, c)
        defaults.set(try? JSONEncoder().encode(c), forKey: columnsKey)
    }
}
