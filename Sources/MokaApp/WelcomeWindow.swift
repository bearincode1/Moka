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
    private var isRoast: Bool { DialogRoast.isRoast(dark: dark) }

    private func openDatabase() { NSApp.sendAction(#selector(AppDelegate.openDatabaseExplorer(_:)), to: nil, from: nil) }
    private func openSettings() { NSApp.sendAction(#selector(AppDelegate.showSettings(_:)), to: nil, from: nil) }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(.tint)
                Text("IDEm").font(DialogRoast.headingNSFont(dark: dark, size: 21).map { Font($0) } ?? .system(size: 26, weight: .bold))
                Text("Lightweight IDE for PHP, JS, HTML & Python")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer().frame(height: 10)
                if isRoast {
                    // One owner of ⌘O at a time: this Roast button here, the SwiftUI shortcut below otherwise.
                    RoastButtonView(kind: .primary(shortcut: "⌘O"), title: "Open Folder…", key: "o", modifiers: [.command],
                                    leadingImage: DialogRoast.enamel(.project, dark: dark)) { browse() }
                    RoastButtonView(kind: .text(quiet: true), title: "Database Explorer",
                                    leadingImage: DialogRoast.enamel(.database, dark: dark)) { openDatabase() }
                    RoastButtonView(kind: .text(quiet: true), title: "Settings & Plugins",
                                    leadingImage: DialogRoast.enamel(.settings, dark: dark)) { openSettings() }
                } else {
                    Button { browse() } label: { Label("Open Folder…", systemImage: "folder") }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut("o", modifiers: [.command])
                    Button { openDatabase() } label: {
                        Label("Database Explorer", systemImage: "cylinder.split.1x2")
                    }
                    Button { openSettings() } label: {
                        Label("Settings & Plugins", systemImage: "gearshape")
                    }
                }
                Spacer()
                Text("Drop a folder here, or run `IDEm <path>` from a terminal.")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            .padding(24)
            .frame(width: 250, alignment: .leading)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(.quaternary.opacity(0.4))

            VStack(alignment: .leading, spacing: 8) {
                TextField("Search projects", text: $model.filter)
                    .textFieldStyle(.roundedBorder)
                if model.filtered.isEmpty {
                    Spacer()
                    Text(model.recents.isEmpty ? "No recent projects yet." : "No matches.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                    Spacer()
                } else {
                    List(model.filtered) { r in
                        Button { open(r.rootPath) } label: {
                            HStack(spacing: 10) {
                                Text(String(r.name.prefix(2)).uppercased())
                                    .font(.system(size: 12, weight: .bold))
                                    .frame(width: 30, height: 30)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(color(for: r.name)))
                                    .foregroundStyle(.white)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(r.name).font(.system(size: 13, weight: .medium))
                                    Text((r.rootPath as NSString).abbreviatingWithTildeInPath)
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Show in Finder") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: r.rootPath) }
                            Button("Remove from Recent Projects") {
                                AppEnvironment.shared.store.removeProject(id: r.id)
                                model.reload()
                            }
                        }
                    }
                    .listStyle(.inset)
                }
            }
            .padding(16)
        }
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

    private func color(for name: String) -> Color {
        let palette: [Color] = [.blue, .purple, .orange, .teal, .pink, .indigo, .green, .red]
        let h = name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xffff }
        return palette[h % palette.count]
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
        window.title = "Welcome to IDEm"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.contentViewController = NSHostingController(rootView: WelcomeView(model: model, open: open, browse: browse))
    }
    required init?(coder: NSCoder) { fatalError() }

    func reload() { model.reload() }
}
