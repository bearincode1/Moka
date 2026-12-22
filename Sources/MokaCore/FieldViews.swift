import AppKit
import SwiftUI

/// The form kit's single-line box (`FieldTextBox`) for SwiftUI sheets.
public struct FieldText: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    let focusOnAppear: Bool
    let label: String
    let secure: Bool
    let leadingSymbol: String?
    let commitsOnEnd: Bool
    let dictation: Bool

    /// `commitsOnEnd`: the binding is written once, on Return or when the field loses focus, and the field keeps its
    /// own text meanwhile. For bindings that reformat what they are given (lists, trimmed values) or save on every write.
    /// `dictation` puts a microphone in the box.
    public init(_ placeholder: String, text: Binding<String>, label: String? = nil, focusOnAppear: Bool = false, secure: Bool = false,
                leadingSymbol: String? = nil, commitsOnEnd: Bool = false, dictation: Bool = false) {
        self.dictation = dictation
        self.leadingSymbol = leadingSymbol
        self.commitsOnEnd = commitsOnEnd
        self.placeholder = placeholder
        _text = text
        self.label = label ?? placeholder
        self.focusOnAppear = focusOnAppear
        self.secure = secure
    }

    public func makeNSView(context: Context) -> FieldTextBox {
        let box = FieldTextBox(placeholder: placeholder, leadingSymbol: leadingSymbol, secure: secure)
        box.field.stringValue = text
        box.field.setAccessibilityLabel(label)
        box.field.delegate = context.coordinator
        box.setContentHuggingPriority(.defaultLow, for: .horizontal)
        if dictation { box.enableDictation() }
        if focusOnAppear {
            DispatchQueue.main.async { [weak box] in if let box { box.window?.makeFirstResponder(box.field) } }
        }
        return box
    }
    public func updateNSView(_ box: FieldTextBox, context: Context) {
        context.coordinator.text = $text
        if commitsOnEnd, box.field.currentEditor() != nil { return }   // the draft is the user's until it is committed
        if box.field.stringValue != text { box.field.stringValue = text }
    }
    public func makeCoordinator() -> Coordinator { Coordinator(text: $text, commitsOnEnd: commitsOnEnd) }

    public final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        let commitsOnEnd: Bool
        init(text: Binding<String>, commitsOnEnd: Bool = false) { self.text = text; self.commitsOnEnd = commitsOnEnd }
        public func controlTextDidChange(_ note: Notification) {
            guard !commitsOnEnd, let field = note.object as? NSTextField else { return }
            text.wrappedValue = field.stringValue
        }
        public func controlTextDidEndEditing(_ note: Notification) {
            guard commitsOnEnd, let field = note.object as? NSTextField else { return }
            if text.wrappedValue != field.stringValue { text.wrappedValue = field.stringValue }
            // Show what was kept, which may be a tidied form of what was typed.
            if field.stringValue != text.wrappedValue { field.stringValue = text.wrappedValue }
        }
    }
}

/// The form kit's pop-up (`FieldPopUpButton`) for SwiftUI sheets.
public struct FieldChoice: NSViewRepresentable {
    let titles: [String]
    let selection: Int
    let label: String
    let onSelect: (Int) -> Void

    public init(titles: [String], selection: Int, label: String, onSelect: @escaping (Int) -> Void) {
        self.titles = titles; self.selection = selection; self.label = label; self.onSelect = onSelect
    }

    public func makeNSView(context: Context) -> FieldPopUpButton {
        let pop = FieldPopUpButton()
        pop.setContentHuggingPriority(.defaultLow, for: .horizontal)
        pop.setAccessibilityLabel(label)
        return pop
    }
    public func updateNSView(_ pop: FieldPopUpButton, context: Context) {
        if pop.itemTitles != titles {
            pop.removeAllItems()
            pop.addItems(withTitles: titles)
        }
        if pop.indexOfSelectedItem != selection { pop.selectItem(at: selection); pop.needsDisplay = true }
        pop.onChange = onSelect
    }
}

/// The form kit's multi-line box (`FieldTextArea`) for SwiftUI sheets.
public struct FieldLongText: NSViewRepresentable {
    @Binding var text: String
    let height: CGFloat
    let label: String
    let dictation: Bool

    /// `dictation` puts a microphone in the box.
    public init(text: Binding<String>, height: CGFloat = 120, label: String, dictation: Bool = false) {
        _text = text; self.height = height; self.label = label; self.dictation = dictation
    }

    public func makeNSView(context: Context) -> FieldTextArea {
        let area = FieldTextArea(editable: true, mono: false, height: height)
        area.textView.string = text
        area.textView.delegate = context.coordinator
        area.textView.setAccessibilityLabel(label)
        if dictation { area.enableDictation() }
        return area
    }
    public func updateNSView(_ area: FieldTextArea, context: Context) {
        context.coordinator.text = $text
        if area.textView.string != text { area.textView.string = text }
    }
    public func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    public final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        public func textDidChange(_ note: Notification) {
            guard let view = note.object as? NSTextView else { return }
            text.wrappedValue = view.string
        }
    }
}

/// The label over a field of the form kit.
public struct FieldLabel: View {
    let title: String
    public init(_ title: String) { self.title = title }
    public var body: some View {
        Text(title).font(Font(UI.Font.ui(12, .medium))).foregroundStyle(Color(nsColor: UI.secondaryText))
    }
}

/// The chrome's quiet segmented control for SwiftUI sheets.
public struct FieldSegments: NSViewRepresentable {
    let titles: [String]
    let selection: Int
    let onSelect: (Int) -> Void

    public init(titles: [String], selection: Int, onSelect: @escaping (Int) -> Void) {
        self.titles = titles; self.selection = selection; self.onSelect = onSelect
    }
    public func makeNSView(context: Context) -> QuietSegmentedControl {
        let c = QuietSegmentedControl(titles: titles)
        c.select(selection, notify: false)
        return c
    }
    public func updateNSView(_ c: QuietSegmentedControl, context: Context) {
        if c.selectedSegment != selection { c.select(selection, notify: false) }
        c.onSelect = onSelect
    }
}

/// The toolbars' search field for SwiftUI screens; empties on Escape.
public struct ChromeSearch: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String

    public init(_ placeholder: String, text: Binding<String>) { self.placeholder = placeholder; _text = text }

    public func makeNSView(context: Context) -> ChromeSearchField {
        let f = ChromeSearchField()
        f.placeholderString = placeholder
        f.setAccessibilityLabel(placeholder)
        f.delegate = context.coordinator
        f.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return f
    }
    public func updateNSView(_ f: ChromeSearchField, context: Context) {
        context.coordinator.text = $text
        if f.stringValue != text { f.stringValue = text }
    }
    public func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    @MainActor public final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        public func controlTextDidChange(_ n: Notification) {
            if let f = n.object as? NSSearchField { text.wrappedValue = f.stringValue }
        }
    }
}

/// A Folio line icon in a SwiftUI screen (the SF Symbol where the kit has no twin), in the current foreground style.
public struct FolioGlyph: View {
    let symbol: String
    let size: CGFloat
    public init(_ symbol: String, size: CGFloat = 14) { self.symbol = symbol; self.size = size }
    public var body: some View {
        Image(nsImage: FolioIconButton.glyph(symbol, size: size) ?? NSImage()).renderingMode(.template)
    }
}

/// A title with its Folio icon before it (the SF Symbol where Folio has none).
public struct FolioLabel: View {
    let title: String, symbol: String
    let size: CGFloat
    public init(_ title: String, _ symbol: String, size: CGFloat = 14) { self.title = title; self.symbol = symbol; self.size = size }
    public var body: some View {
        HStack(spacing: 5) { FolioGlyph(symbol, size: size).accessibilityHidden(true); Text(title) }
    }
}

/// `FolioIconButton` for SwiftUI screens.
public struct FolioIconAction: NSViewRepresentable {
    let symbol: String, tip: String
    let action: () -> Void
    public init(_ symbol: String, tip: String, action: @escaping () -> Void) { self.symbol = symbol; self.tip = tip; self.action = action }
    public func makeNSView(context: Context) -> FolioIconButton {
        FolioIconButton(symbol: symbol, tip: tip, target: context.coordinator, action: #selector(Coordinator.run))
    }
    public func updateNSView(_ b: FolioIconButton, context: Context) { context.coordinator.action = action }
    public func makeCoordinator() -> Coordinator { Coordinator(action) }

    @MainActor public final class Coordinator: NSObject {
        var action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        @objc func run() { action() }
    }
}
