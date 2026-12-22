import AppKit
import SwiftUI
import UniformTypeIdentifiers
import MokaCore

/// State and actions behind Settings › Appearance: which theme each appearance uses, and the theme list.
@MainActor
final class AppearanceModel: ObservableObject {
    enum Kind { case builtIn, imported, custom
        var label: String {
            switch self { case .builtIn: "built-in"; case .imported: "imported"; case .custom: "custom" }
        }
    }

    struct ImportError: LocalizedError {
        var errorDescription: String? {
            "Not a theme file. Expected a VS Code theme (with \"colors\" or \"tokenColors\") or a Moka theme (with \"chrome\", \"editor\" or \"tokens\")."
        }
    }

    struct NotDeletable: LocalizedError {
        var errorDescription: String? { "Built-in themes can't be deleted. Duplicate one to make your own copy." }
    }

    let store: ThemeStore
    let registry: ThemeRegistry
    private let readSettings: () -> AppSettings
    private let writeSettings: ((inout AppSettings) -> Void) -> Void
    private let reapply: () -> Void
    var reapplyAction: () -> Void { reapply }
    private var observer: NSObjectProtocol?

    /// Every theme, completed (no missing colours), built-ins first.
    @Published private(set) var themes: [Theme] = []
    @Published var selectedID: String?

    init(store: ThemeStore, registry: ThemeRegistry,
         readSettings: @escaping () -> AppSettings,
         writeSettings: @escaping ((inout AppSettings) -> Void) -> Void,
         reapply: @escaping () -> Void) {
        self.store = store; self.registry = registry
        self.readSettings = readSettings; self.writeSettings = writeSettings; self.reapply = reapply
        refresh()
        observer = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    /// The model the Settings window uses: the app's theme store and window sweep. Settings are read and written
    /// through the window's `SettingsModel`, so the tabs share one copy (a second copy would overwrite the other's edits).
    static func live(settings: SettingsModel) -> AppearanceModel {
        AppearanceModel(store: AppEnvironment.shared.themeStore, registry: .shared,
                        readSettings: { [unowned settings] in settings.settings },
                        writeSettings: { [unowned settings] change in change(&settings.settings) },
                        reapply: { ThemeApplier.reapplyAll() })
    }

    func refresh() {
        let new = registry.all.map(ThemeDerivation.complete)
        if new != themes { themes = new }
        if let s = selectedID, !new.contains(where: { $0.id == s }) { selectedID = nil }
    }

    var lightThemes: [Theme] { themes.filter { !$0.isDark } }
    var darkThemes: [Theme] { themes.filter(\.isDark) }

    var appearance: String { readSettings().theme }
    func setAppearance(_ v: String) {
        objectWillChange.send()
        writeSettings { $0.theme = v }
        reapply()
    }

    func themeID(dark: Bool) -> String { dark ? readSettings().darkThemeID : readSettings().lightThemeID }
    func setThemeID(_ id: String, dark: Bool) {
        objectWillChange.send()
        writeSettings { if dark { $0.darkThemeID = id } else { $0.lightThemeID = id } }
        reapply()
    }

    // MARK: Islands overrides

    enum IslandsMode: String, CaseIterable { case themeDefault, on, off }

    var islandsMode: IslandsMode {
        get { readSettings().islandsOverride.map { $0 ? .on : .off } ?? .themeDefault }
        set { changeSettings { $0.islandsOverride = newValue == .themeDefault ? nil : newValue == .on } }
    }

    /// The style in effect for the current appearance (theme value unless overridden).
    private var currentStyle: ThemeStyle {
        let dark = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return registry.resolvedStyle(dark: dark, settings: readSettings())
    }
    private var currentTheme: Theme {
        let dark = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return registry.resolvedTheme(dark: dark)
    }
    /// Whether the chrome/editor opacities have any visible effect: over a window material, or over a Roast theme's
    /// painted backdrop (built-in Roast with islands on, which applies them with material none).
    /// Folio II paints a matte frame (no backdrop shows through), so opacity only matters over a material.
    static func opacityApplies(style: ThemeStyle, theme: Theme) -> Bool { style.material != "none" }
    var opacityApplies: Bool { Self.opacityApplies(style: currentStyle, theme: currentTheme) }
    var cornerRadius: Double {
        get { currentStyle.cornerRadius }
        set { changeSettings { $0.cornerRadiusOverride = newValue } }
    }
    var gap: Double {
        get { currentStyle.gap }
        set { changeSettings { $0.gapOverride = newValue } }
    }
    var metricsOverridden: Bool { readSettings().cornerRadiusOverride != nil || readSettings().gapOverride != nil }
    func useThemeIslandMetrics() {
        changeSettings { $0.cornerRadiusOverride = nil; $0.gapOverride = nil }
    }

    // MARK: Transparency and vibrancy

    var material: String {
        get { currentStyle.material }
        set { changeSettings { $0.materialOverride = newValue } }
    }
    var chromeOpacity: Double {
        get { currentStyle.chromeOpacity }
        set { changeSettings { $0.chromeOpacityOverride = newValue } }
    }
    var editorOpacity: Double {
        get { currentStyle.editorOpacity }
        set { changeSettings { $0.editorOpacityOverride = newValue } }
    }
    var vibrancyOverridden: Bool {
        let s = readSettings()
        return s.materialOverride != nil || s.chromeOpacityOverride != nil || s.editorOpacityOverride != nil
    }
    /// True while any layout or transparency override moves the window away from Folio II.
    var folioOverridden: Bool { readSettings().hasAppearanceOverrides }
    /// Clears every layout and transparency override, so the theme's Folio values apply again.
    func restoreFolioDefaults() { changeSettings { $0.resetAppearanceOverrides() } }
    func useThemeVibrancy() {
        changeSettings { $0.materialOverride = nil; $0.chromeOpacityOverride = nil; $0.editorOpacityOverride = nil }
    }
    /// Code on a see-through surface is harder to read: warn below 0.85 (only matters over a material or a Roast backdrop).
    var editorOpacityWarning: String? {
        let s = currentStyle
        guard Self.opacityApplies(style: s, theme: currentTheme), s.editorOpacity < 0.85 else { return nil }
        return "Code is harder to read on a see-through editor. Keep it at 85% or more."
    }

    private func changeSettings(_ change: (inout AppSettings) -> Void) {
        objectWillChange.send()
        writeSettings(change)
        reapply()
    }

    func kind(of t: Theme) -> Kind {
        guard let user = registry.userThemes.first(where: { $0.id == t.id }) else { return .builtIn }
        return user.source?.hasPrefix(ThemeStore.duplicatePrefix) == true ? .custom : .imported
    }

    func isEditable(_ t: Theme) -> Bool { kind(of: t) != .builtIn }

    /// Copies any theme to a new user theme named "<name> Copy" and selects it.
    @discardableResult
    func duplicate(id: String) throws -> Theme {
        guard let t = registry.theme(id: id) else { throw CocoaError(.fileNoSuchFile) }
        let copy = try store.duplicate(t, name: "\(t.name) Copy")
        refresh()
        selectedID = copy.id
        reapply()
        return copy
    }

    /// The id to open in the colour editor: the theme itself when it is a user theme, else a fresh duplicate of it.
    func editableID(for id: String) throws -> String {
        if let t = themes.first(where: { $0.id == id }), isEditable(t) { return id }
        return try duplicate(id: id).id
    }

    /// Deletes a user theme. A light/dark slot that pointed at it falls back to the built-in default
    /// (unless the delete uncovered a built-in with the same id, which then stays selected).
    func delete(id: String) throws {
        guard let t = themes.first(where: { $0.id == id }), isEditable(t) else { throw NotDeletable() }
        try store.delete(id: id)
        if registry.theme(id: id) == nil {
            let s = readSettings()
            if s.lightThemeID == id || s.darkThemeID == id {
                writeSettings {
                    if $0.lightThemeID == id { $0.lightThemeID = BuiltInThemes.lightID }
                    if $0.darkThemeID == id { $0.darkThemeID = BuiltInThemes.darkID }
                }
            }
        }
        refresh()
        if selectedID == id { selectedID = nil }
        reapply()
    }

    /// Installs a theme file, VS Code or Moka format (told apart by its keys), selects it, and returns a summary.
    func importTheme(at url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        let data = try h.read(upToCount: VSCodeThemeImport.maxBytes + 1) ?? Data()
        guard data.count <= VSCodeThemeImport.maxBytes else { throw CocoaError(.fileReadTooLarge) }
        let text = VSCodeThemeImport.stripJSONC(String(decoding: data, as: UTF8.self))
        guard var dict = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { throw ImportError() }

        let summary: String, id: String
        if dict["tokenColors"] != nil || dict["colors"] != nil {
            let result = try store.importVSCode(url: url)
            summary = result.summary
            id = result.theme.id
        } else if dict["chrome"] != nil || dict["editor"] != nil || dict["tokens"] != nil {
            let fileName = url.deletingPathExtension().lastPathComponent
            dict["id"] = fileName
            if dict["name"] == nil { dict["name"] = fileName }
            if dict["isDark"] == nil, let bg = ((dict["editor"] as? [String: Any])?["background"] as? String).flatMap(ThemeColor.parse) {
                dict["isDark"] = Contrast.luminance(bg) < 0.5
            }
            let t = try JSONDecoder().decode(Theme.self, from: JSONSerialization.data(withJSONObject: dict))
            let saved = try store.saveNew(t, name: t.name, source: t.source ?? "file:\(url.lastPathComponent)")
            summary = "Imported \(saved.name)"
            id = saved.id
        } else {
            throw ImportError()
        }
        refresh()
        selectedID = id
        reapply()
        return summary
    }

    /// The theme's file in Finder; for a built-in, the themes folder.
    func reveal(id: String) {
        if let url = store.fileURL(for: id) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            try? FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
            NSWorkspace.shared.open(store.directory)
        }
    }

    /// Folio palette strip: side panel, paper, action (else accent), then five token colours.
    static func swatches(_ t: Theme) -> [Color] {
        let hexes = [t.chrome["panel"], t.editor["background"], t.chrome["action"] ?? t.chrome["accent"]]
            + ["keyword", "string", "number", "function", "comment"].map { t.tokens[$0] }
        return hexes.map { $0.flatMap(ThemeColor.parse).map(Color.init(nsColor:)) ?? .clear }
    }
}

/// Settings › Appearance.
struct AppearanceSettingsView: View {
    @ObservedObject var model: AppearanceModel
    @State private var message: String?
    @State private var confirmDelete: Theme?
    @State private var editing: EditTarget?

    private struct EditTarget: Identifiable { let id: String }

    var body: some View {
        SettingsPage {
            SettingsSection("Theme assignments") {
                SettingsRow("Appearance") {
                    SettingsChoice(options: [("system", "Sync with macOS"), ("light", "Light"), ("dark", "Dark")],
                                   selection: Binding(get: { model.appearance }, set: { model.setAppearance($0) }), label: "Appearance")
                }
                themePicker("Light theme", dark: false, themes: model.lightThemes)
                themePicker("Dark theme", dark: true, themes: model.darkThemes)
            }
            SettingsSection("Theme library") {
                themeList
                buttons
                if let message { SettingsNote(message) }
            }
            SettingsSection("Islands layout") {
                SettingsRow("Islands", controlWidth: 280) {
                    let modes: [AppearanceModel.IslandsMode] = [.themeDefault, .on, .off]
                    FieldSegments(titles: ["Theme default", "On", "Off"], selection: modes.firstIndex(of: model.islandsMode) ?? 0) { model.islandsMode = modes[$0] }
                }
                SettingsRow("Corner radius", controlWidth: 280) {
                    HStack {
                        Slider(value: Binding(get: { model.cornerRadius }, set: { model.cornerRadius = $0.rounded() }),
                               in: ThemeRegistry.cornerRadiusRange, step: 1)
                            .accessibilityLabel("Corner radius")
                        Text("\(Int(model.cornerRadius)) pt").monospacedDigit().frame(width: 40, alignment: .trailing)
                    }
                }
                SettingsRow("Gap", controlWidth: 280) {
                    HStack {
                        Slider(value: Binding(get: { model.gap }, set: { model.gap = $0.rounded() }),
                               in: ThemeRegistry.gapRange, step: 1)
                            .accessibilityLabel("Gap")
                        Text("\(Int(model.gap)) pt").monospacedDigit().frame(width: 40, alignment: .trailing)
                    }
                }
                if model.metricsOverridden {
                    KitButton("Use the Theme's Radius and Gap") { model.useThemeIslandMetrics() }
                }
            }
            SettingsSection("Transparency") {
                SettingsRow("Background material") {
                    SettingsChoice(options: [("none", "None"), ("sidebar", "Sidebar"), ("underWindow", "Under window"),
                                             ("headerView", "Header"), ("popover", "Popover")],
                                   selection: Binding(get: { model.material }, set: { model.material = $0 }), label: "Background material")
                }
                SettingsRow("Chrome opacity", controlWidth: 280) {
                    HStack {
                        Slider(value: Binding(get: { model.chromeOpacity }, set: { model.chromeOpacity = ($0 * 100).rounded() / 100 }),
                               in: ThemeRegistry.opacityRange)
                            .accessibilityLabel("Chrome opacity")
                        Text("\(Int((model.chromeOpacity * 100).rounded()))%").monospacedDigit().frame(width: 40, alignment: .trailing)
                    }
                }
                .disabled(!model.opacityApplies)
                SettingsRow("Editor opacity", controlWidth: 280) {
                    HStack {
                        Slider(value: Binding(get: { model.editorOpacity }, set: { model.editorOpacity = ($0 * 100).rounded() / 100 }),
                               in: ThemeRegistry.opacityRange)
                            .accessibilityLabel("Editor opacity")
                        Text("\(Int((model.editorOpacity * 100).rounded()))%").monospacedDigit().frame(width: 40, alignment: .trailing)
                    }
                }
                .disabled(!model.opacityApplies)
                if let w = model.editorOpacityWarning {
                    FolioLabel(w, "exclamationmark.triangle").font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(Color(nsColor: UI.Status.warning))
                }
                if model.vibrancyOverridden {
                    KitButton("Use the Theme's Transparency") { model.useThemeVibrancy() }
                }
            }
            if model.folioOverridden {
                SettingsSection("Folio II") {
                    SettingsNote("Your layout or transparency differs from the Folio II design.")
                    KitButton("Restore Folio Defaults") { model.restoreFolioDefaults() }
                }
            }
        }
        .sheet(item: $editing) { target in
            if let t = model.registry.theme(id: target.id) {
                ThemeEditorSheet(theme: t, appearance: model) { editing = nil }
            } else {
                VStack(spacing: 12) {
                    Text("That theme no longer exists.")
                    RoastButtonView(kind: .primary(shortcut: nil), title: "Close", key: "\r") { editing = nil }
                }
                .padding(24)
            }
        }
        .confirmationDialog("Delete “\(confirmDelete?.name ?? "")”?", isPresented: Binding(
            get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }), presenting: confirmDelete) { t in
            Button("Delete", role: .destructive) { run { try model.delete(id: t.id); return "Deleted \(t.name)." } }
        } message: { _ in
            Text("Its file is deleted from Moka's themes folder. If a light or dark slot used it, that slot goes back to the default theme.")
        }
    }

    private func themePicker(_ title: String, dark: Bool, themes: [Theme]) -> some View {
        var options = themes.map { (value: $0.id, title: $0.name) }
        // Keep an unknown id selectable so the pop-up never shows blank; the registry already falls back.
        if !themes.contains(where: { $0.id == model.themeID(dark: dark) }) {
            options.append((model.themeID(dark: dark), "Missing theme (using default)"))
        }
        return SettingsRow(title) {
            SettingsChoice(options: options, selection: Binding(get: { model.themeID(dark: dark) }, set: { model.setThemeID($0, dark: dark) }),
                           label: title)
        }
    }

    /// The theme library: a list in the form kit's box, its selected row on the chrome's selection colour.
    private var themeList: some View {
        ChromeReader { chrome in
            let box = RoundedRectangle(cornerRadius: FieldStyle.radius, style: .continuous)
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(model.themes) { t in
                        Button { model.selectedID = t.id } label: {
                            row(t)
                                .padding(.horizontal, UI.Space.s)
                                .frame(height: 30)
                                .background(RoundedRectangle(cornerRadius: UI.Radius.medium, style: .continuous)
                                    .fill(model.selectedID == t.id ? Color(nsColor: chrome.selectionWash) : .clear))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(model.selectedID == t.id ? [.isSelected] : [])
                    }
                }
                .padding(4)
            }
            .frame(height: 208)
            .background(box.fill(Color(nsColor: chrome.inputFill)))
            .overlay(box.stroke(Color(nsColor: chrome.inputRim), lineWidth: 1))
            .accessibilityLabel("Theme library")
        }
    }

    private func row(_ t: Theme) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 0) {
                ForEach(Array(AppearanceModel.swatches(t).enumerated()), id: \.offset) { _, c in
                    Rectangle().fill(c).frame(width: 12, height: 16)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: UI.Radius.small))
            .overlay(RoundedRectangle(cornerRadius: UI.Radius.small).stroke(Color(nsColor: UI.dynamic { $0.hairline }), lineWidth: 1))
            Text(t.name)
            if model.selectedID == t.id {
                FolioGlyph("checkmark", size: 12).accessibilityHidden(true)
            }
            Spacer()
            Text(t.isDark ? "Dark" : "Light").font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(Color(nsColor: UI.secondaryText))
            Text(model.kind(of: t).label)
                .font(Font(UI.Font.ui(10)))
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(Capsule().fill(Color(nsColor: UI.dynamic { $0.fill })))
        }
    }

    private var selected: Theme? { model.themes.first { $0.id == model.selectedID } }

    private var buttons: some View {
        HStack {
            KitButton("Duplicate") { run { let c = try model.duplicate(id: selected!.id); return "Created \(c.name)." } }
                .disabled(selected == nil)
            KitButton("Edit…") {
                run {
                    let original = selected!.id
                    let id = try model.editableID(for: original)
                    editing = EditTarget(id: id)
                    return id == original ? nil : "Built-in themes are read-only, so Moka made an editable copy."
                }
            }
            .disabled(selected == nil)
            KitButton("Delete") { confirmDelete = selected }
                .disabled(selected.map { !model.isEditable($0) } ?? true)
            Spacer()
            KitButton("Import…") { importFile() }
            KitButton("Reveal in Finder") { model.reveal(id: selected?.id ?? "") }
        }
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a VS Code theme or a Moka theme (.json)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run { try model.importTheme(at: url) }
    }

    private func run(_ action: () throws -> String?) {
        do { message = try action() } catch { message = error.localizedDescription }
    }
}

/// Owns the editor model for one sheet presentation.
private struct ThemeEditorSheet: View {
    @StateObject private var model: ThemeEditorModel
    let onDone: () -> Void

    init(theme: Theme, appearance: AppearanceModel, onDone: @escaping () -> Void) {
        let reapply = appearance.reapplyAction
        _model = StateObject(wrappedValue: ThemeEditorModel(
            theme: theme,
            store: appearance.store, registry: appearance.registry, reapply: reapply))
        self.onDone = onDone
    }

    var body: some View { ThemeEditorView(model: model, onDone: onDone).font(Font(UI.Font.ui(UI.Font.base))).onDisappear { model.flush() } }
}
