import AppKit
import SwiftUI
import MokaCore

/// The fonts Settings › Editor › Typography offers, read from the fonts installed on this Mac plus the bundled ones.
enum FontChoices {
    typealias Option = (value: String, title: String)

    /// Interface typefaces: Instrument Sans (bundled, the Folio II default), the system font, then every other family.
    /// `current` is kept as an option even when it is not installed, so the pop-up never shows a wrong selection.
    static func interface(current: String, families: [String] = NSFontManager.shared.availableFontFamilies) -> [Option] {
        let folio = UITokens.interfaceDefaultFamily, system = UITokens.systemFamily
        var options: [Option] = [(folio, "\(folio) (default)"), (system, "System (SF Pro)")]
        let others = families.filter { $0 != folio && !$0.hasPrefix(".") }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        options += others.map { ($0, $0) }
        if !options.contains(where: { $0.value == current }) { options.append((current, "\(current) (not installed)")) }
        return options
    }

    /// Editor typefaces: every installed monospaced family, as the PostScript name of its upright regular face
    /// (what `AppSettings.fontName` stores), plus SF Mono. `current` is kept as an option when it is not in the list.
    static func editor(current: String, families: [String] = NSFontManager.shared.availableFontFamilies) -> [Option] {
        var options: [Option] = []
        for family in families where !family.hasPrefix(".") {
            guard let face = regularFace(of: family), let font = NSFont(name: face, size: 13), font.isFixedPitch else { continue }
            options.append((face, family))
        }
        if NSFont(name: "SFMono-Regular", size: 13) != nil, !options.contains(where: { $0.value == "SFMono-Regular" }) {
            options.append(("SFMono-Regular", "SF Mono"))
        }
        options.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        if !options.contains(where: { $0.value == current }) {
            let title = NSFont(name: current, size: 13).map { "\($0.familyName ?? current) (\($0.fontName))" } ?? "\(current) (not installed)"
            options.insert((current, title), at: 0)
        }
        return options
    }

    /// The PostScript name of `family`'s upright face closest to regular weight.
    static func regularFace(of family: String) -> String? {
        guard let members = NSFontManager.shared.availableMembers(ofFontFamily: family) else { return nil }
        // Each member is [PostScript name, style name, weight (5 = regular), traits].
        let upright = members.filter { member in
            let traits = NSFontTraitMask(rawValue: UInt((member[safe: 3] as? NSNumber)?.uintValue ?? 0))
            return !traits.contains(.italicFontMask)
        }
        let best = (upright.isEmpty ? members : upright).min { a, b in
            abs(((a[safe: 2] as? NSNumber)?.intValue ?? 5) - 5) < abs(((b[safe: 2] as? NSNumber)?.intValue ?? 5) - 5)
        }
        return best?[safe: 0] as? String
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

/// Settings › Editor › Typography: the interface font and size (applied at launch) and the editor's (applied at once).
struct TypographySection: View {
    @ObservedObject var model: SettingsModel
    @State private var interfaceFonts: [FontChoices.Option] = []
    @State private var editorFonts: [FontChoices.Option] = []

    /// The interface font and size were changed since launch, so what is on screen is not what Settings says.
    private var needsRestart: Bool {
        let chosen = UITokens.Interface(settingsFamily: model.settings.interfaceFontFamily, size: model.settings.interfaceFontSize)
        return chosen != (UITokens.interface ?? UITokens.Interface(family: UITokens.appFamily, scale: 1))
    }

    var body: some View {
        SettingsSection("Typography") {
            SettingsRow("Interface font", caption: "Menus, panels and the rest of the app") {
                SettingsChoice(options: interfaceFonts, selection: $model.settings.interfaceFontFamily, label: "Interface font")
            }
            SettingsRow("Interface size", controlWidth: 140) {
                FieldStepper(value: Binding(get: { Int(model.settings.interfaceFontSize) }, set: { model.settings.interfaceFontSize = Double($0) }),
                             range: UITokens.interfaceSizes, label: "Interface size", unit: "pt")
            }
            if needsRestart {
                HStack(spacing: UI.Space.m) {
                    SettingsNote("Moka uses the new interface font and size after a restart.")
                    Spacer(minLength: 0)
                    if Relaunch.isAvailable {
                        KitButton("Restart Now") { Relaunch.request() }
                    }
                }
            }
            SettingsRow("Editor font", caption: "Code, terminal, diffs and query results") {
                SettingsChoice(options: editorFonts, selection: $model.settings.fontName, label: "Editor font")
            }
            SettingsRow("Editor size", controlWidth: 140) {
                FieldStepper(value: Binding(get: { Int(model.settings.fontSize) }, set: { model.settings.fontSize = Double($0) }),
                             range: 8...32, label: "Editor size", unit: "pt")
            }
        }
        .onAppear(perform: loadFonts)
    }

    private func loadFonts() {
        interfaceFonts = FontChoices.interface(current: model.settings.interfaceFontFamily)
        editorFonts = FontChoices.editor(current: model.settings.fontName)
    }
}

/// Quits Moka and opens it again once it has exited. Only for the app bundle: a `swift run` binary cannot be reopened.
@MainActor enum Relaunch {
    static var isAvailable: Bool { Bundle.main.bundleURL.pathExtension == "app" }
    /// Set while a restart is under way; the app delegate clears it when quitting is cancelled.
    static var pending = false

    static func request() {
        pending = true
        NSApp.terminate(nil)
    }

    /// Called as the app terminates: starts a shell that waits for this process to exit, then reopens the bundle.
    static func launchIfPending() {
        guard pending, isAvailable else { return }
        let waiter = Process()
        waiter.executableURL = URL(fileURLWithPath: "/bin/sh")
        waiter.arguments = ["-c", "while kill -0 \(getpid()) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$0\"",
                            Bundle.main.bundleURL.path]
        try? waiter.run()
    }
}
