import AppKit
import SwiftUI
import MokaCore

/// Hands its content the chrome of the colour scheme in effect, and again whenever the active theme changes.
struct ChromeReader<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @State private var themeTick = 0
    private let content: (ChromeTheme) -> Content
    init(@ViewBuilder _ content: @escaping (ChromeTheme) -> Content) { self.content = content }

    var body: some View {
        let _ = themeTick
        content(ThemeRegistry.shared.resolvedChrome(dark: scheme == .dark))
            .onReceive(NotificationCenter.default.publisher(for: ThemeRegistry.didChange)) { _ in themeTick += 1 }
    }
}

/// A Settings page: its sections in one readable column that scrolls.
struct SettingsPage<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) { content() }
                .padding(.horizontal, UI.Space.xl)
                .padding(.top, 20)
                .padding(.bottom, 28)
                .frame(maxWidth: 680, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A section of a Settings page: a quiet heading on a hairline, as in the form kit's sheets, over its rows.
struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content
    init(_ title: String, @ViewBuilder content: @escaping () -> Content) { self.title = title; self.content = content }

    var body: some View {
        ChromeReader { chrome in
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Text(title).font(Font(UI.Font.ui(12, .semibold))).foregroundStyle(Color(nsColor: chrome.text))
                        .accessibilityAddTraits(.isHeader)
                    Rectangle().fill(Color(nsColor: chrome.inputRim)).frame(height: 1)
                }
                content()
            }
        }
    }
}

/// One setting: its name (and what it does) on the left, its control on the right.
struct SettingsRow<Control: View>: View {
    let label: String
    var caption: String?
    /// Width of the control's column; nil lets the control size itself.
    var controlWidth: CGFloat?
    @ViewBuilder let control: () -> Control

    init(_ label: String, caption: String? = nil, controlWidth: CGFloat? = 260, @ViewBuilder control: @escaping () -> Control) {
        self.label = label; self.caption = caption; self.controlWidth = controlWidth; self.control = control
    }

    var body: some View {
        ChromeReader { chrome in
            HStack(alignment: .center, spacing: UI.Space.l) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(label).font(Font(UI.Font.ui(UI.Font.base))).foregroundStyle(Color(nsColor: chrome.text))
                    if let caption {
                        Text(caption).font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(Color(nsColor: chrome.secondaryText))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: UI.Space.s)
                control().frame(width: controlWidth)
            }
            .frame(minHeight: 30)
        }
    }
}

/// An on/off setting: a `SettingsRow` ending in a switch tinted with the theme's accent.
struct SettingsSwitch: View {
    let label: String
    var caption: String?
    @Binding var isOn: Bool
    init(_ label: String, caption: String? = nil, isOn: Binding<Bool>) { self.label = label; self.caption = caption; _isOn = isOn }

    var body: some View {
        SettingsRow(label, caption: caption, controlWidth: nil) {
            Toggle(label, isOn: $isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
}

/// Explanatory text under a setting.
struct SettingsNote: View {
    let text: String
    var color: NSColor?
    init(_ text: String, color: NSColor? = nil) { self.text = text; self.color = color }
    var body: some View {
        ChromeReader { chrome in
            Text(text).font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(Color(nsColor: color ?? chrome.secondaryText))
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }
}

/// The form kit's pop-up over typed options.
struct SettingsChoice<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    let label: String

    var body: some View {
        FieldChoice(titles: options.map(\.title), selection: options.firstIndex { $0.value == selection } ?? 0, label: label) {
            if options.indices.contains($0) { selection = options[$0].value }
        }
    }
}

/// A button in the form kit's box: the input fill and rim, so it sits with the fields around it.
struct KitButton: View {
    let title: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false
    init(_ title: String, action: @escaping () -> Void) { self.title = title; self.action = action }

    var body: some View {
        ChromeReader { chrome in
            let box = RoundedRectangle(cornerRadius: FieldStyle.radius, style: .continuous)
            let fill = hovering && isEnabled ? (chrome.inputFill.blended(withFraction: 0.06, of: chrome.text) ?? chrome.inputFill) : chrome.inputFill
            Button(action: action) {
                Text(title).font(Font(UI.Font.ui(UI.Font.base, .medium))).foregroundStyle(Color(nsColor: chrome.text))
                    .lineLimit(1).fixedSize()
                    .padding(.horizontal, 14).frame(height: 32)
                    .background(box.fill(Color(nsColor: fill)))
                    .overlay(box.stroke(Color(nsColor: chrome.inputRim), lineWidth: 1))
                    .contentShape(box)
            }
            .buttonStyle(.plain)
            .opacity(isEnabled ? 1 : 0.45)
            .onHover { hovering = $0 }
        }
    }
}

/// A whole number in the form kit's box, stepped with − and +.
struct FieldStepper: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    let label: String
    var unit = ""

    static func stepped(_ value: Int, by delta: Int, in range: ClosedRange<Int>) -> Int { min(range.upperBound, max(range.lowerBound, value + delta)) }

    var body: some View {
        ChromeReader { chrome in
            let box = RoundedRectangle(cornerRadius: FieldStyle.radius, style: .continuous)
            HStack(spacing: 0) {
                step("minus", -1, "Decrease \(label)", chrome)
                Text(unit.isEmpty ? "\(value)" : "\(value) \(unit)")
                    .font(Font(UI.Font.ui(UI.Font.base))).monospacedDigit().foregroundStyle(Color(nsColor: chrome.text))
                    .frame(maxWidth: .infinity)
                step("plus", 1, "Increase \(label)", chrome)
            }
            .frame(height: FieldStyle.height)
            .background(box.fill(Color(nsColor: chrome.inputFill)))
            .overlay(box.stroke(Color(nsColor: chrome.inputRim), lineWidth: 1))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue("\(value)")
            .accessibilityAdjustableAction { direction in
                value = Self.stepped(value, by: direction == .increment ? 1 : -1, in: range)
            }
        }
    }

    private func step(_ symbol: String, _ delta: Int, _ help: String, _ chrome: ChromeTheme) -> some View {
        let next = Self.stepped(value, by: delta, in: range)
        return Button { value = next } label: {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color(nsColor: next == value ? chrome.secondaryText.withAlphaComponent(0.4) : chrome.secondaryText))
                .frame(width: 36, height: FieldStyle.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(next == value)
        .help(help)
    }
}

/// A card that groups the fields of one item in a list of them (an agent profile).
struct SettingsCard<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        ChromeReader { chrome in
            VStack(alignment: .leading, spacing: UI.Space.m) { content() }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color(nsColor: chrome.inputRim), lineWidth: 1))
        }
    }
}

/// A field of the form kit inside a card: its label over the control.
struct KitField<Content: View>: View {
    let label: String
    @ViewBuilder let content: () -> Content
    init(_ label: String, @ViewBuilder content: @escaping () -> Content) { self.label = label; self.content = content }
    var body: some View {
        ChromeReader { chrome in
            VStack(alignment: .leading, spacing: 6) {
                Text(label).font(Font(UI.Font.ui(12, .medium))).foregroundStyle(Color(nsColor: chrome.secondaryText))
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
