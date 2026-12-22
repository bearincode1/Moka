import AppKit
import SwiftUI
import MokaCore

@MainActor
final class WelcomeModel: ObservableObject {
    @Published var recents: [ProjectRecord] = []
    @Published var filter = ""
    func reload() { recents = AppEnvironment.shared.store.recentProjects() }
    var filtered: [ProjectRecord] {
        guard !filter.isEmpty else { return recents }
        return recents.filter { $0.name.localizedCaseInsensitiveContains(filter) || $0.rootPath.localizedCaseInsensitiveContains(filter) }
    }
}

struct WelcomeView: View {
    @ObservedObject var model: WelcomeModel
    let open: (String) -> Void
    let browse: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var themeTick = 0   // bumped when the active theme changes, to re-read the Roast state

    private var dark: Bool { _ = themeTick; return scheme == .dark }
    private var chrome: ChromeTheme { ThemeRegistry.shared.resolvedChrome(dark: dark) }

    private func openDatabase() { NSApp.sendAction(#selector(AppDelegate.openDatabaseExplorer(_:)), to: nil, from: nil) }
    private func openSettings() { NSApp.sendAction(#selector(AppDelegate.showSettings(_:)), to: nil, from: nil) }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                if let art = FolioArt.mokaPot(dark: dark) {
                    Image(nsImage: art).resizable().aspectRatio(contentMode: .fit)
                        .frame(width: 190, alignment: .leading)
                        .padding(.leading, -12)
                        .accessibilityHidden(true)
                }
                Text("MOKA").font(Font(UI.Font.mono(11, .semibold))).tracking(1.6)
                    .foregroundStyle(Color(nsColor: chrome.accent))
                Text("Moka").font(Font(UI.Font.display(34, weight: 560)))
                    .foregroundStyle(Color(nsColor: chrome.text))
                Text("Lightweight IDE for PHP, JS, HTML & Python")
                    .font(Font(UI.Font.ui(14))).foregroundStyle(Color(nsColor: chrome.secondaryText))
                Spacer().frame(height: 10)
                // One owner of ⌘O: this button.
                RoastButtonView(kind: .primary(shortcut: "⌘O"), title: "Open Folder…", key: "o", modifiers: [.command],
                                leadingImage: DialogRoast.enamel(.project, dark: dark)) { browse() }
                RoastButtonView(kind: .text(quiet: true), title: "Database Explorer",
                                leadingImage: DialogRoast.enamel(.database, dark: dark)) { openDatabase() }
                RoastButtonView(kind: .text(quiet: true), title: "Settings & Plugins",
                                leadingImage: DialogRoast.enamel(.settings, dark: dark)) { openSettings() }
                Spacer()
                Text("Drop a folder here, or run `moka <path>` from a terminal.")
                    .font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(Color(nsColor: chrome.secondaryText))
            }
            .font(Font(UI.Font.ui(13)))
            .padding(28)
            .frame(width: 280, alignment: .leading)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Color(nsColor: chrome.panel))

            VStack(alignment: .leading, spacing: 12) {
                Text("Recent projects").font(Font(UI.Font.display(22, weight: 540)))
                    .foregroundStyle(Color(nsColor: chrome.text))
                    .padding(.top, 8)
                FieldText("Search projects", text: $model.filter, leadingSymbol: "magnifyingglass")
                    .frame(height: FieldStyle.height)
                if model.filtered.isEmpty {
                    Spacer()
                    Text(model.recents.isEmpty ? "No recent projects yet." : "No matches.")
                        .font(Font(UI.Font.ui(13))).foregroundStyle(Color(nsColor: chrome.secondaryText))
                        .frame(maxWidth: .infinity)
                    Spacer()
                } else {
                    List(model.filtered) { r in
                        Button { open(r.rootPath) } label: {
                            HStack(spacing: 10) {
                                Image(nsImage: FolioBadge.image(r.name, side: 32, theme: chrome))
                                    .frame(width: 32, height: 32)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(r.name).font(Font(UI.Font.ui(14, .medium))).foregroundStyle(Color(nsColor: chrome.text))
                                    Text((r.rootPath as NSString).abbreviatingWithTildeInPath)
                                        .font(Font(UI.Font.mono(11))).foregroundStyle(Color(nsColor: chrome.secondaryText))
                                        .lineLimit(1).truncationMode(.middle)
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .contextMenu {
                            Button("Reveal in Finder") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: r.rootPath) }
                            Button("Remove from Recent Projects") {
                                AppEnvironment.shared.store.removeProject(id: r.id)
                                model.reload()
                            }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .padding(24)
            .background(Color(nsColor: chrome.editor))
        }
        .tint(Color(nsColor: chrome.accent))
        .frame(minWidth: 720, minHeight: 440)
        .onReceive(NotificationCenter.default.publisher(for: ThemeRegistry.didChange)) { _ in themeTick += 1 }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url { DispatchQueue.main.async { open(url.path) } }
                }
            }
            return true
        }
    }
}

@MainActor
final class WelcomeWindowController: NSWindowController {
    private let model = WelcomeModel()

    init(open: @escaping (String) -> Void, browse: @escaping () -> Void) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 460),
                              styleMask: [.titled, .closable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.title = "Welcome to Moka"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.contentViewController = NSHostingController(rootView: WelcomeView(model: model, open: open, browse: browse).font(Font(UI.Font.ui(UI.Font.base))))
    }
    required init?(coder: NSCoder) { fatalError() }

    func reload() { model.reload() }
}
