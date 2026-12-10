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
    @Published var auth: DatabaseAuth
    /// Vault settings being edited. `tokenFile` is empty while it is the default, so the field shows its placeholder.
    @Published var vault: VaultSettings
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

    static let defaultTokenFile = VaultSettings().tokenFile

    init(config: ConnectionConfig, password: String?, technology: DataSourceTechnology? = nil,
         environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.technology = technology
        auth = config.auth
        var v = config.vault ?? VaultSettings()
        if v.tokenFile == Self.defaultTokenFile { v.tokenFile = "" }
        if v.address.trimmingCharacters(in: .whitespaces).isEmpty, let env = environment["VAULT_ADDR"] { v.address = env }
        vault = v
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

    /// The Keychain password to save: only for User & Password; Vault and No auth keep none.
    var passwordToStore: String? { auth == .password && !password.isEmpty ? password : nil }

    var config: ConnectionConfig {
        var cfg = ConnectionConfig(id: id, name: name.isEmpty ? "\(host)" : name, kind: kind, host: host,
                         port: Int(port) ?? kind.defaultPort(tls: useTLS), user: user,
                         database: database.isEmpty ? nil : database, useTLS: useTLS, tlsVerify: tlsVerify,
                         ssh: useSSH ? SSHTunnelConfig(host: sshHost, port: Int(sshPort) ?? 22, user: sshUser, identityFile: sshKey.isEmpty ? nil : sshKey) : nil,
                         readOnly: readOnly, color: color == "none" ? nil : color)
        cfg.authMode = auth == .password ? nil : auth
        if auth == .vault {
            var v = vault
            if v.tokenFile.trimmingCharacters(in: .whitespaces).isEmpty { v.tokenFile = Self.defaultTokenFile }
            cfg.vault = v
        }
        return cfg
    }

    var passwordDidChange: Bool { password != initialPassword }

    func test() {
        testing = true; testResult = nil; serverVersion = nil
        let cfg = config, pw = passwordToStore ?? ""
        Task {
            do {
                let (c, reusedUntil) = try await DatabaseClient.connectDetailed(cfg, password: pw.isEmpty ? nil : pw)
                let r = try? await c.execute(cfg.kind == .mysql ? "SELECT VERSION()" : "SELECT version()", maxRows: 1)
                await c.close()
                testOK = true
                serverVersion = r?.rows.first?.first.flatMap { $0 }
                testResult = "Succeeded" + (serverVersion.map { ", server version \($0)" } ?? "")
                    + (reusedUntil.map { " · " + DatabaseClient.validUntilText($0) } ?? "")
            } catch {
                testOK = false
                testResult = error.localizedDescription
            }
            testing = false
        }
    }
}

/// The connection form, built from the form kit: labels over `FieldText` boxes, sections under quiet headings.
struct ConnectionEditorForm: View {
    @ObservedObject var model: ConnectionEditorModel
    @Environment(\.colorScheme) private var scheme
    @State private var themeTick = 0   // bumped when the active theme changes, to re-read `theme`
    private var theme: ChromeTheme { _ = themeTick; return ThemeRegistry.shared.resolvedChrome(dark: scheme == .dark) }
    private var isRoast: Bool { _ = themeTick; return RoastStyle.for(ThemeRegistry.shared.resolvedTheme(dark: scheme == .dark)) != nil }

    /// A field of the form kit: its label over the control, which takes the column's width.
    private func field<C: View>(_ label: String, width: CGFloat? = nil, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(Font(UI.Font.ui(12, .medium))).foregroundColor(Color(nsColor: theme.secondaryText))
            content()
        }
        .frame(width: width)
        .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
    }

    private func pair<A: View, B: View>(@ViewBuilder _ a: () -> A, @ViewBuilder _ b: () -> B) -> some View {
        HStack(alignment: .top, spacing: UI.Space.m) { a(); b() }
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text(title).font(Font(UI.Font.ui(12, .semibold))).foregroundColor(Color(nsColor: theme.text))
                Rectangle().fill(Color(nsColor: theme.inputRim)).frame(height: 1)
            }
            content()
        }
    }

    private func check(_ title: String, _ isOn: Binding<Bool>) -> some View {
        Toggle(title, isOn: isOn).toggleStyle(.checkbox).font(Font(UI.Font.ui(13)))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 10) {
                    Image(nsImage: (model.technology ?? DataSourceTechnology.forKind(model.kind)).icon(size: 22))
                    Text(model.technology?.name ?? model.kind.displayName)
                        .font(Font(isRoast ? UI.Font.heading(20) : UI.Font.ui(16, .semibold)))
                        .foregroundColor(Color(nsColor: theme.text))
                    Spacer()
                }
                section("General") {
                    field("Name") { FieldText("Shown in the database tree", text: $model.name, label: "Name") }
                    pair({ field("Host") { FieldText("Host", text: $model.host) } },
                         { field("Port", width: 96) { FieldText("Port", text: $model.port) } })
                    field("Authentication", width: 220) {
                        FieldChoice(titles: Self.authTitles, selection: Self.authOrder.firstIndex(of: model.auth) ?? 0,
                                    label: "Authentication") { model.auth = Self.authOrder[$0] }
                    }
                    switch model.auth {
                    case .password:
                        pair({ field("User") { FieldText("User", text: $model.user) } },
                             { field("Password") { FieldText("Password", text: $model.password, secure: true) } })
                    case .none:
                        field("User") { FieldText("User", text: $model.user) }
                    case .vault:
                        vaultFields
                    }
                    field("Database (optional)") { FieldText("All databases", text: $model.database, label: "Database") }
                    check("Read-only (refuse writes)", $model.readOnly)
                    testRow
                }
                section("SSH Tunnel") {
                    check("Connect through SSH tunnel", $model.useSSH)
                    if model.useSSH {
                        pair({ field("SSH host") { FieldText("Host", text: $model.sshHost, label: "SSH host") } },
                             { field("Port", width: 96) { FieldText("Port", text: $model.sshPort, label: "SSH port") } })
                        pair({ field("SSH user") { FieldText("User", text: $model.sshUser, label: "SSH user") } },
                             { field("Key file (optional)") { FieldText("Identity file", text: $model.sshKey, label: "Key file") } })
                    }
                }
                section("Options") {
                    check(model.kind == .mysql ? "Use TLS" : "Use HTTPS", $model.useTLS)
                    check("Verify certificate", $model.tlsVerify).disabled(!model.useTLS)
                    field("Color", width: 180) {
                        FieldChoice(titles: ConnectionEditorModel.colors.map(\.capitalized),
                                    selection: ConnectionEditorModel.colors.firstIndex(of: model.color) ?? 0,
                                    label: "Color") { model.color = ConnectionEditorModel.colors[$0] }
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 22)
            .padding(.bottom, 20)
        }
        .background(Color(nsColor: theme.panel))
        .font(Font(UI.Font.ui(UI.Font.base)))
        .tint(Color(nsColor: theme.accent))
        .onReceive(NotificationCenter.default.publisher(for: ThemeRegistry.didChange)) { _ in themeTick += 1 }
    }

    private static let authOrder: [DatabaseAuth] = [.password, .vault, .none]
    private static let authTitles = ["User & Password", "Vault", "No auth"]
    private static let secretTypes: [VaultSecretType] = [.dynamicRole, .keyValue]

    @ViewBuilder private var vaultFields: some View {
        field("Address") { FieldText("e.g.: https://vault.example.com:8200", text: $model.vault.address, label: "Vault address") }
        field("Secret") { FieldText("e.g.: database/creds/my-role", text: $model.vault.secret, label: "Vault secret") }
        field("Token file") { FieldText("Default: $HOME/.vault-token", text: $model.vault.tokenFile, label: "Vault token file") }
        field("SSL certificate") { FieldText("Path to certificate", text: $model.vault.caCertificate, label: "Vault SSL certificate") }
        field("Namespace") { FieldText("e.g.: namespace", text: $model.vault.namespace, label: "Vault namespace") }
        field("Secret type", width: 220) {
            FieldChoice(titles: ["Dynamic role", "Key/value"],
                        selection: Self.secretTypes.firstIndex(of: model.vault.secretType) ?? 0,
                        label: "Secret type") { model.vault.secretType = Self.secretTypes[$0] }
        }
        let kv = model.vault.secretType == .keyValue
        pair({ field("Username key") { FieldText("e.g.: username", text: $model.vault.usernameKey, label: "Vault username key") }.disabled(!kv) },
             { field("Password key") { FieldText("e.g.: password", text: $model.vault.passwordKey, label: "Vault password key") }.disabled(!kv) })
    }

    private var testRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button { model.test() } label: {
                    Text("Test Connection").font(Font(UI.Font.ui(13, .medium))).foregroundColor(Color(nsColor: theme.text))
                        .padding(.horizontal, 14).frame(height: 32)
                        .background(RoundedRectangle(cornerRadius: FieldStyle.radius, style: .continuous).fill(Color(nsColor: theme.inputFill)))
                        .overlay(RoundedRectangle(cornerRadius: FieldStyle.radius, style: .continuous).stroke(Color(nsColor: theme.inputRim), lineWidth: 1))
                }
                .buttonStyle(.plain).disabled(model.testing)
                if model.testing { ProgressView().controlSize(.small) }
                Spacer()
            }
            if let r = model.testResult {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: model.testOK ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundColor(model.testOK ? Color(nsColor: UI.Status.success) : Color(nsColor: UI.Status.danger))
                    Text(r).font(Font(UI.Font.ui(12)))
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
    private(set) lazy var buttons = DialogButtonRow(confirm: "OK", target: self, confirmAction: #selector(save), cancelAction: #selector(cancel))

    init(model: ConnectionEditorModel, onSave: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.model = model; self.onSave = onSave; self.onCancel = onCancel
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = ThemedView()
        let form = NSHostingView(rootView: ConnectionEditorForm(model: model))
        let bar = ThemedView(); bar.topBorder = true
        for v in [form, bar] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(v) }
        let okButton = buttons
        bar.addSubview(okButton)
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 540), root.heightAnchor.constraint(equalToConstant: 700),
            form.topAnchor.constraint(equalTo: root.topAnchor), form.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            form.trailingAnchor.constraint(equalTo: root.trailingAnchor), form.bottomAnchor.constraint(equalTo: bar.topAnchor),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor), bar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: root.bottomAnchor), bar.heightAnchor.constraint(equalToConstant: 60),
            okButton.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -24), okButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])
        view = root
    }

    @objc private func save() { onSave() }
    @objc private func cancel() { onCancel() }
}
