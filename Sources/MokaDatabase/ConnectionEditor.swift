import AppKit
import SwiftUI
import MokaCore

@MainActor
final class ConnectionEditorModel: ObservableObject {
    @Published var name: String
    @Published var kind: DatabaseKind { didSet { if kind != oldValue { updateDefaultPort(old: oldValue, oldTLS: useTLS) } } }
    @Published var host: String
    @Published var port: String
    @Published var user: String
    @Published var password: String
    @Published var database: String
    @Published var useTLS: Bool { didSet { if useTLS != oldValue { updateDefaultPort(old: kind, oldTLS: oldValue) } } }
    @Published var tlsVerify: Bool
    @Published var readOnly: Bool
    @Published var color: String
    @Published var useSSH: Bool
    @Published var sshHost: String
    @Published var sshPort: String
    @Published var sshUser: String
    @Published var sshKey: String
    @Published var testing = false
    @Published var testResult: String?
    @Published var testOK = false
    @Published var serverVersion: String?
    /// Technology chosen in the New Data Source chooser (nil when editing an existing connection).
    let technology: DataSourceTechnology?

    let id: UUID
    let passwordChanged: () -> Bool = { true }
    private var initialPassword: String

    static let colors = ["none", "red", "orange", "yellow", "green", "blue", "purple", "gray"]

    init(config: ConnectionConfig, password: String?, technology: DataSourceTechnology? = nil) {
        self.technology = technology
        id = config.id; name = config.name; kind = config.kind; host = config.host; port = String(config.port)
        user = config.user; self.password = password ?? ""; initialPassword = password ?? ""
        database = config.database ?? ""; useTLS = config.useTLS; tlsVerify = config.tlsVerify
        readOnly = config.readOnly; color = config.color ?? "none"
        useSSH = config.ssh != nil
        sshHost = config.ssh?.host ?? ""; sshPort = String(config.ssh?.port ?? 22)
        sshUser = config.ssh?.user ?? ""; sshKey = config.ssh?.identityFile ?? ""
    }

    private func updateDefaultPort(old: DatabaseKind, oldTLS: Bool) {
        if Int(port) == old.defaultPort(tls: oldTLS) || port.isEmpty { port = String(kind.defaultPort(tls: useTLS)) }
    }

    var config: ConnectionConfig {
        ConnectionConfig(id: id, name: name.isEmpty ? "\(host)" : name, kind: kind, host: host,
                         port: Int(port) ?? kind.defaultPort(tls: useTLS), user: user,
                         database: database.isEmpty ? nil : database, useTLS: useTLS, tlsVerify: tlsVerify,
                         ssh: useSSH ? SSHTunnelConfig(host: sshHost, port: Int(sshPort) ?? 22, user: sshUser, identityFile: sshKey.isEmpty ? nil : sshKey) : nil,
                         readOnly: readOnly, color: color == "none" ? nil : color)
    }

    var passwordDidChange: Bool { password != initialPassword }

    func test() {
        testing = true; testResult = nil; serverVersion = nil
        let cfg = config, pw = password
        Task {
            do {
                let c = try await DatabaseClient.connect(cfg, password: pw.isEmpty ? nil : pw)
                let r = try? await c.execute(cfg.kind == .mysql ? "SELECT VERSION()" : "SELECT version()", maxRows: 1)
                await c.close()
                testOK = true
                serverVersion = r?.rows.first?.first.flatMap { $0 }
                testResult = "Succeeded" + (serverVersion.map { ", server version \($0)" } ?? "")
            } catch {
                testOK = false
                testResult = error.localizedDescription
            }
            testing = false
        }
    }
}

/// New UI style connection form: grouped sections, link-style "Test Connection", flat OK / Cancel.
struct ConnectionEditorForm: View {
    @ObservedObject var model: ConnectionEditorModel
    @Environment(\.colorScheme) private var scheme
    @State private var themeTick = 0   // bumped when the active theme changes, to re-read `theme`
    private var theme: ChromeTheme { _ = themeTick; return ThemeRegistry.shared.resolvedChrome(dark: scheme == .dark) }

    private func field(_ placeholder: String, _ text: Binding<String>, secure: Bool = false) -> some View {
        Group {
            if secure { SecureField(placeholder, text: text) } else { TextField(placeholder, text: text) }
        }
        .textFieldStyle(.plain)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: UI.Radius.medium).fill(Color(nsColor: theme.inputFill)))
        .overlay(RoundedRectangle(cornerRadius: UI.Radius.medium).stroke(Color(nsColor: theme.inputRim), lineWidth: 1))
    }

    private func row<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(label).foregroundColor(Color(nsColor: theme.secondaryText)).frame(width: 92, alignment: .leading)
            content()
        }
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 12, weight: .semibold))
                Rectangle().fill(Color(nsColor: theme.border == theme.editor ? theme.selected : theme.border)).frame(height: 1)
            }
            content()
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 8) {
                    Image(nsImage: (model.technology ?? DataSourceTechnology.forKind(model.kind)).icon(size: 20))
                    Text(model.technology?.name ?? model.kind.displayName).font(.system(size: 15, weight: .semibold))
                    Spacer()
                }
                section("General") {
                    row("Name") { field("Name", $model.name) }
                    row("Host") {
                        field("Host", $model.host)
                        Text("Port").foregroundColor(Color(nsColor: theme.secondaryText))
                        field("Port", $model.port).frame(width: 72)
                    }
                    row("User") { field("User", $model.user) }
                    row("Password") { field("Password", $model.password, secure: true) }
                    row("Database") { field("Database (optional)", $model.database) }
                    row("") {
                        Toggle("Read-only (refuse writes)", isOn: $model.readOnly).toggleStyle(.checkbox)
                        Spacer()
                    }
                    row("") { testRow }
                }
                section("SSH Tunnel") {
                    row("") { Toggle("Connect through SSH tunnel", isOn: $model.useSSH).toggleStyle(.checkbox); Spacer() }
                    if model.useSSH {
                        row("SSH host") {
                            field("Host", $model.sshHost)
                            Text("Port").foregroundColor(Color(nsColor: theme.secondaryText))
                            field("Port", $model.sshPort).frame(width: 72)
                        }
                        row("SSH user") { field("User", $model.sshUser) }
                        row("Key file") { field("Identity file (optional)", $model.sshKey) }
                    }
                }
                section("Options") {
                    row("") { Toggle(model.kind == .mysql ? "Use TLS" : "Use HTTPS", isOn: $model.useTLS).toggleStyle(.checkbox); Spacer() }
                    row("") { Toggle("Verify certificate", isOn: $model.tlsVerify).toggleStyle(.checkbox).disabled(!model.useTLS); Spacer() }
                    row("Color") {
                        Menu {
                            ForEach(ConnectionEditorModel.colors, id: \.self) { c in Button(c.capitalized) { model.color = c } }
                        } label: { Text(model.color.capitalized) }
                        .menuStyle(.borderlessButton).fixedSize()
                        Spacer()
                    }
                }
            }
            .font(.system(size: 13))
            .padding(20)
        }
        .background(Color(nsColor: theme.panel))
        .onReceive(NotificationCenter.default.publisher(for: ThemeRegistry.didChange)) { _ in themeTick += 1 }
    }

    private var testRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button { model.test() } label: { Text("Test Connection").foregroundColor(Color(nsColor: theme.accent)) }
                    .buttonStyle(.plain).disabled(model.testing)
                if model.testing { ProgressView().controlSize(.small) }
                Spacer()
            }
            if let r = model.testResult {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: model.testOK ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundColor(model.testOK ? Color(nsColor: UI.Status.success) : Color(nsColor: UI.Status.danger))
                    Text(r).font(.system(size: 12))
                        .foregroundColor(model.testOK ? Color(nsColor: UI.Status.success) : Color(nsColor: UI.Status.danger))
                        .lineLimit(4).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// AppKit container: SwiftUI form + flat Cancel / OK buttons bottom-right.
@MainActor
final class ConnectionEditorController: NSViewController {
    let model: ConnectionEditorModel
    private let onSave: () -> Void
    private let onCancel: () -> Void
    private lazy var okButton = FlatButton(title: "OK", style: .primary, target: self, action: #selector(save))
    private lazy var cancelButton = FlatButton(title: "Cancel", style: .secondary, target: self, action: #selector(cancel))

    init(model: ConnectionEditorModel, onSave: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.model = model; self.onSave = onSave; self.onCancel = onCancel
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = ThemedView()
        let form = NSHostingView(rootView: ConnectionEditorForm(model: model))
        let bar = ThemedView(); bar.topBorder = true
        okButton.keyEquivalent = "\r"; cancelButton.keyEquivalent = "\u{1b}"
        for v in [form, bar] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(v) }
        for v in [cancelButton, okButton] as [NSView] { bar.addSubview(v) }
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 520), root.heightAnchor.constraint(equalToConstant: 640),
            form.topAnchor.constraint(equalTo: root.topAnchor), form.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            form.trailingAnchor.constraint(equalTo: root.trailingAnchor), form.bottomAnchor.constraint(equalTo: bar.topAnchor),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor), bar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: root.bottomAnchor), bar.heightAnchor.constraint(equalToConstant: 52),
            okButton.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -16), okButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            cancelButton.trailingAnchor.constraint(equalTo: okButton.leadingAnchor, constant: -8), cancelButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])
        view = root
    }

    @objc private func save() { onSave() }
    @objc private func cancel() { onCancel() }
}
