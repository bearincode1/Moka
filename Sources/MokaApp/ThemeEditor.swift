import AppKit
import SwiftUI
import MokaCore

/// The theme being edited: changes show in the preview at once and are saved (debounced) to the theme's file.
@MainActor
final class ThemeEditorModel: ObservableObject {
    enum Section: CaseIterable { case chrome, editor, tokens }

    static let chromeKeys = ["panel", "editor", "border", "hover", "selected", "treeSelection", "accent", "text", "secondaryText"]
    static let editorKeys = ["background", "foreground", "gutterBackground", "gutterText", "gutterCurrentText", "currentLine",
                             "selection", "errorColor", "warningColor", "infoColor", "addedColor", "modifiedColor", "deletedColor"]
    static let tokenKeys = ["keyword", "type", "function", "variable", "string", "number", "comment", "operator", "tag", "attribute",
                            "punctuation", "constant", "annotation", "escape", "heading", "link", "plain"]
    /// Token colours below this ratio against the editor background are flagged (comments are allowed to be quieter).
    static func tokenFloor(_ key: String) -> Double { key == "comment" ? 2.0 : 3.0 }

    let store: ThemeStore
    let registry: ThemeRegistry
    let preview: ThemePreviewView
    private let debounce: TimeInterval
    private let reapply: () -> Void
    private var pendingSave: DispatchWorkItem?

    /// The raw theme as it will be written (only what the user or the original file set).
    @Published private(set) var theme: Theme {
        didSet { completed = ThemeDerivation.complete(theme); preview.theme = completed }
    }
    /// The theme with every colour filled in, as Moka will draw it.
    @Published private(set) var completed: Theme
    @Published var lastError: String?

    var name: String {
        get { theme.name }
        set { guard newValue != theme.name else { return }; theme.name = newValue; scheduleSave() }
    }

    init(theme: Theme, store: ThemeStore, registry: ThemeRegistry, debounce: TimeInterval = 0.3, reapply: @escaping () -> Void) {
        self.theme = theme
        self.store = store; self.registry = registry
        self.debounce = debounce; self.reapply = reapply
        let done = ThemeDerivation.complete(theme)
        completed = done
        preview = ThemePreviewView(theme: done)
    }

    /// The colour Moka uses for a key (derived when the theme leaves it out).
    func color(section: Section, key: String) -> NSColor {
        let dict: [String: String]
        switch section {
        case .chrome: dict = completed.chrome
        case .editor: dict = completed.editor
        case .tokens: dict = completed.tokens
        }
        return dict[key].flatMap(ThemeColor.parse) ?? .gray
    }

    func setColor(_ c: NSColor, section: Section, key: String) {
        let hex = ThemeColor.hex(c)
        switch section {
        case .chrome: guard theme.chrome[key] != hex else { return }; theme.chrome[key] = hex
        case .editor: guard theme.editor[key] != hex else { return }; theme.editor[key] = hex
        case .tokens: guard theme.tokens[key] != hex else { return }; theme.tokens[key] = hex
        }
        scheduleSave()
    }

    /// The islands backdrop as the theme sets it (nil = derived from the surfaces).
    var backdrop: NSColor? { theme.style.windowBackground.flatMap(ThemeColor.parse) }
    func setBackdrop(_ c: NSColor?) {
        let hex = c.map(ThemeColor.hex)
        guard theme.style.windowBackground != hex else { return }
        theme.style.windowBackground = hex
        scheduleSave()
    }

    /// Set when a hand-picked backdrop is too close to the panel or editor colour for islands to read as separate.
    var backdropWarning: String? {
        guard let w = backdrop else { return nil }
        let panel = color(section: .chrome, key: "panel"), editor = color(section: .editor, key: "background")
        let worst = min(Contrast.ratio(w, panel), Contrast.ratio(w, editor))
        guard worst < ThemeDerivation.backdropFloor else { return nil }
        return String(format: "The window backdrop is too close to the panel or editor color (%.2f:1, needs %.2f:1); Moka will adjust it when islands are on.",
                      worst, ThemeDerivation.backdropFloor)
    }

    /// Token key → contrast ratio, for token colours that are hard to read on the editor background.
    var tokenWarnings: [String: Double] {
        let bg = color(section: .editor, key: "background")
        var out: [String: Double] = [:]
        for k in Self.tokenKeys {
            let r = Contrast.ratio(color(section: .tokens, key: k), bg)
            if r < Self.tokenFloor(k) { out[k] = r }
        }
        return out
    }

    /// The built-in this theme was duplicated from, if any.
    var original: Theme? {
        guard let s = theme.source, s.hasPrefix(ThemeStore.duplicatePrefix) else { return nil }
        let id = String(s.dropFirst(ThemeStore.duplicatePrefix.count))
        return registry.builtIns.first { $0.id == id }
    }
    var canReset: Bool { original != nil }

    /// Puts back the original built-in's colours and style; keeps this theme's id, name and origin.
    func resetToOriginal() {
        guard let o = original else { return }
        var t = theme
        t.isDark = o.isDark; t.chrome = o.chrome; t.editor = o.editor; t.tokens = o.tokens; t.style = o.style
        guard t != theme else { return }
        theme = t
        scheduleSave()
    }

    private func scheduleSave() {
        pendingSave?.cancel()
        let item = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.flush() } }
        pendingSave = item
        DispatchQueue.main.asyncAfter(deadline: .now() + debounce, execute: item)
    }

    /// Writes any pending change now (called by the debounce and when the editor closes).
    func flush() {
        guard let item = pendingSave else { return }
        item.cancel()
        pendingSave = nil
        do {
            try store.save(theme)
            lastError = nil
            reapply()
        } catch {
            lastError = "Couldn't save the theme: \(error.localizedDescription)"
        }
    }

    static func label(_ key: String) -> String {
        var k = key
        if k.hasSuffix("Color") { k.removeLast(5) }
        var out = ""
        for ch in k {
            if ch.isUppercase { out += " " + ch.lowercased() } else { out.append(ch) }
        }
        return out.prefix(1).uppercased() + out.dropFirst()
    }
}

/// The colour editor sheet: colour wells on the left, the live preview on the right.
struct ThemeEditorView: View {
    @ObservedObject var model: ThemeEditorModel
    let onDone: () -> Void

    private let columns = [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)]

    var body: some View {
        VStack(spacing: 0) {
            DialogHeader(title: "Edit Theme").frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 14)
            HStack(alignment: .top, spacing: 16) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 6) {
                            FieldLabel("Name")
                            FieldText("Theme name", text: Binding(get: { model.name }, set: { model.name = $0 }), label: "Name")
                        }
                        section("Chrome", .chrome, ThemeEditorModel.chromeKeys)
                        backdropRow
                        if let w = model.backdropWarning { warning(w) }
                        section("Editor", .editor, ThemeEditorModel.editorKeys)
                        section("Syntax", .tokens, ThemeEditorModel.tokenKeys)
                    }
                    .padding(.trailing, 8)
                }
                .frame(width: 400)
                ThemePreview(view: model.preview)
                    .frame(width: 380, height: 300)
                    .clipShape(RoundedRectangle(cornerRadius: UI.Radius.large, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: UI.Radius.large, style: .continuous).strokeBorder(Color(nsColor: UI.dynamic { $0.hairline })))
            }
            .padding(.horizontal, 20).padding(.bottom, 14)
            Rectangle().fill(Color(nsColor: UI.dynamic { $0.hairline })).frame(height: 1)
            HStack(spacing: UI.Space.s) {
                if let e = model.lastError { Text(e).font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(Color(nsColor: UI.Status.danger)) }
                Spacer()
                if model.canReset {
                    RoastButtonView(kind: .text(quiet: false), title: "Reset to Original") { model.resetToOriginal() }
                }
                RoastButtonView(kind: .primary(shortcut: "↩"), title: "Done", key: "\r") { model.flush(); onDone() }
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(width: 840, height: 620)
        .background(Color(nsColor: UI.dynamic { $0.panel }))
    }

    private func section(_ title: String, _ s: ThemeEditorModel.Section, _ keys: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(Font(UI.Font.ui(UI.Font.base, .semibold)))
            LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                ForEach(keys, id: \.self) { k in
                    HStack(spacing: 6) {
                        // Wells first, so they line up in a column whatever the length of the names.
                        ColorPicker(ThemeEditorModel.label(k), selection: Binding(
                            get: { Color(nsColor: model.color(section: s, key: k)) },
                            set: { model.setColor(NSColor($0), section: s, key: k) }))
                            .labelsHidden()
                        Text(ThemeEditorModel.label(k)).lineLimit(1)
                        if s == .tokens, let r = model.tokenWarnings[k] {
                            FolioGlyph("exclamationmark.triangle", size: 13).foregroundStyle(Color(nsColor: UI.Status.warning))
                                .help(String(format: "Hard to read: %.1f:1 against the editor background (aim for %.0f:1).", r, ThemeEditorModel.tokenFloor(k)))
                        }
                    }
                }
            }
        }
    }

    private var backdropRow: some View {
        HStack {
            ColorPicker("Window backdrop (islands)", selection: Binding(
                get: { Color(nsColor: model.backdrop ?? ThemeColor.parse(model.completed.style.windowBackground ?? "") ?? .gray) },
                set: { model.setBackdrop(NSColor($0)) }))
            if model.backdrop != nil {
                KitButton("Use Derived") { model.setBackdrop(nil) }
            } else {
                Text("Derived").font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(Color(nsColor: UI.secondaryText))
            }
        }
    }

    private func warning(_ s: String) -> some View {
        Label { Text(s) } icon: { FolioGlyph("exclamationmark.triangle", size: 12) }
            .font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(Color(nsColor: UI.Status.warning))
    }
}
