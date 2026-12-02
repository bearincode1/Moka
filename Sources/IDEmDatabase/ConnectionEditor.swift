import AppKit
import SwiftUI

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

    let id: UUID
    let passwordChanged: () -> Bool = { true }
    private var initialPassword: String

    static let colors = ["none", "red", "orange", "yellow", "green", "blue", "purple", "gray"]

    init(config: ConnectionConfig, password: String?) {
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
        testing = true; testResult = nil
        let cfg = config, pw = password
        Task {
            do {
                let c = try await DatabaseClient.connect(cfg, password: pw.isEmpty ? nil : pw)
                let r = try? await c.execute(cfg.kind == .mysql ? "SELECT VERSION()" : "SELECT version()", maxRows: 1)
                await c.close()
                testOK = true
                testResult = "Connection successful" + (r?.rows.first?.first.flatMap { $0 }.map { " (server \($0))" } ?? "")
            } catch {
                testOK = false
                testResult = error.localizedDescription
            }
            testing = false
        }
    }
}

struct ConnectionEditorView: View {
    @ObservedObject var model: ConnectionEditorModel
    var onSave: () -> Void
    var onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Form {
                Section {
                    TextField("Name", text: $model.name)
                    Picker("Type", selection: $model.kind) {
                        ForEach(DatabaseKind.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    HStack {
                        TextField("Host", text: $model.host)
                        TextField("Port", text: $model.port).frame(width: 70)
                    }
                    TextField("User", text: $model.user)
                    SecureField("Password", text: $model.password)
                    TextField("Database", text: $model.database)
                    Picker("Color", selection: $model.color) {
                        ForEach(ConnectionEditorModel.colors, id: \.self) { Text($0.capitalized).tag($0) }
                    }
                    Toggle("Read-only (refuse writes)", isOn: $model.readOnly)
                }
                Section("Security") {
                    Toggle(model.kind == .mysql ? "Use TLS" : "Use HTTPS", isOn: $model.useTLS)
                    Toggle("Verify certificate", isOn: $model.tlsVerify).disabled(!model.useTLS)
                    Toggle("Connect through SSH tunnel", isOn: $model.useSSH)
                    if model.useSSH {
                        HStack {
                            TextField("SSH host", text: $model.sshHost)
                            TextField("Port", text: $model.sshPort).frame(width: 70)
                        }
                        TextField("SSH user", text: $model.sshUser)
                        TextField("Identity file (optional)", text: $model.sshKey)
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Button("Test Connection") { model.test() }.disabled(model.testing)
                if model.testing { ProgressView().controlSize(.small) }
                if let r = model.testResult {
                    Text(r).foregroundStyle(model.testOK ? Color.green : Color.red).lineLimit(3).font(.callout)
                }
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Save", action: onSave).keyboardShortcut(.defaultAction)
            }
            .padding([.horizontal, .bottom])
        }
        .frame(width: 480, height: model.useSSH ? 640 : 560)
    }
}
