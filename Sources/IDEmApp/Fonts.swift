import AppKit
import IDEmCore
import CoreText

/// Registers every bundled .ttf in Resources/Fonts (all SIL OFL): JetBrains Mono for the editor, plus the Roast themes' Fraunces (headings), Instrument Sans (UI) and IBM Plex Mono (code).
enum BundledFonts {
    static func register() {
        var dirs: [URL] = []
        if let r = Bundle.main.resourceURL { dirs.append(r.appendingPathComponent("Fonts")) }
        // Development builds (`swift run`): <repo>/Resources/Fonts
        dirs.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/Fonts"))
        for dir in dirs {
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            let fonts = files.filter { $0.pathExtension.lowercased() == "ttf" }
            guard !fonts.isEmpty else { continue }
            CTFontManagerRegisterFontURLs(fonts as CFArray, .process, true, nil)
            return
        }
    }
}
