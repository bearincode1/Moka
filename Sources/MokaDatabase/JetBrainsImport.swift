import Foundation

/// A folder holding a JetBrains `dataSources.xml` (and optionally `dataSources.local.xml`).
public struct JetBrainsSource: Equatable, Sendable {
    public var title: String
    public var directory: URL
    public init(title: String, directory: URL) { self.title = title; self.directory = directory }
}

/// One data source found in a JetBrains file. `config == nil` means the driver is not supported.
public struct JetBrainsCandidate: Sendable {
    public var uuid: String
    public var name: String
    public var driver: String
    public var config: ConnectionConfig?
    public init(uuid: String, name: String, driver: String, config: ConnectionConfig?) {
        self.uuid = uuid; self.name = name; self.driver = driver; self.config = config
    }
}

/// Reads DataGrip / PhpStorm data source definitions. Read-only: never writes to JetBrains files.
public enum JetBrainsImport {
    // MARK: Parsing

    public static func parse(dataSources: Data, local: Data?) throws -> [JetBrainsCandidate] {
        let shared = try DataSourcesParser.parse(dataSources)
        let localByUUID: [String: XMLNode] = (try? local.map { try DataSourcesParser.parse($0) })
            .map { Dictionary($0.map { ($0.attrs["uuid"] ?? "", $0) }, uniquingKeysWith: { a, _ in a }) } ?? [:]
        return shared.compactMap { ds in
            guard let uuid = ds.attrs["uuid"], !uuid.isEmpty else { return nil }
            let driver = ds.child("driver-ref")?.text.trimmed ?? ""
            let name = ds.attrs["name"] ?? uuid
            let config = makeConfig(name: name, driver: driver, shared: ds, local: localByUUID[uuid])
            return JetBrainsCandidate(uuid: uuid, name: name, driver: driver, config: config)
        }
    }

    private static func makeConfig(name: String, driver: String, shared: XMLNode, local: XMLNode?) -> ConnectionConfig? {
        let d = driver.lowercased()
        let kind: DatabaseKind
        if d.hasPrefix("mysql") || d.hasPrefix("mariadb") { kind = .mysql }
        else if d.hasPrefix("clickhouse") { kind = .clickhouse }
        else { return nil }
        guard let url = parseURL(shared.child("jdbc-url")?.text.trimmed ?? "") else { return nil }

        var props: [String: String] = [:]
        // The local file's properties win over the shared file's.
        for node in [shared, local] {
            for p in node?.child("jdbc-additional-properties")?.children(named: "property") ?? [] {
                if let n = p.attrs["name"] { props[n] = p.attrs["value"] ?? "" }
            }
        }
        let sslConfig = local?.child("ssl-config")
        let sslEnabled = sslConfig?.child("enabled")?.text.trimmed.lowercased() == "true"
        // REQUIRE (or no mode) encrypts without checking the certificate; the VERIFY_* modes check it.
        let sslMode = sslConfig?.child("mode")?.text.trimmed.uppercased() ?? ""
        let verifies = ["VERIFY_CA", "VERIFY_FULL", "VERIFY_IDENTITY"].contains(sslMode)
        let useTLS = sslEnabled || (kind == .clickhouse && url.https)
            || (kind == .clickhouse && url.port == 8443)
        let user = local?.child("user-name")?.text.trimmed ?? ""
        var cfg = ConnectionConfig(name: name, kind: kind, host: url.host,
                                   port: url.port ?? kind.defaultPort(tls: useTLS),
                                   user: user, database: url.database, useTLS: useTLS,
                                   tlsVerify: sslEnabled ? verifies : true)
        switch local?.child("auth-provider")?.text.trimmed.lowercased() {
        case "vault":
            cfg.authMode = .vault
            var v = VaultSettings()
            v.address = props["vault_address"] ?? ""
            v.secret = props["vault_secret"] ?? ""
            if let t = props["vault_token_file"], !t.isEmpty { v.tokenFile = t }
            v.caCertificate = props["vault_certificate"] ?? ""
            v.namespace = props["vault_namespace"] ?? ""
            if let t = props["secret_type"], !t.isEmpty { v.secretType = t == "DYNAMIC_ROLE" ? .dynamicRole : .keyValue }
            if let k = props["username_key"], !k.isEmpty { v.usernameKey = k }
            if let k = props["password_key"], !k.isEmpty { v.passwordKey = k }
            cfg.vault = v
        case "no-auth":
            cfg.authMode = DatabaseAuth.none
        default:
            break
        }
        return cfg
    }

    /// Handles `jdbc:mysql://h:3306/db?x=y`, `jdbc:clickhouse:https://h/db`, and URLs without port or database.
    private static func parseURL(_ s: String) -> (host: String, port: Int?, database: String?, https: Bool)? {
        guard let r = s.range(of: "://") else { return nil }
        let prefix = s[..<r.lowerBound].lowercased()
        let https = prefix.hasSuffix(":https")
        var rest = String(s[r.upperBound...])
        if let q = rest.firstIndex(where: { $0 == "?" || $0 == ";" }) { rest = String(rest[..<q]) }
        var hostPort = rest, database: String?
        if let slash = rest.firstIndex(of: "/") {
            hostPort = String(rest[..<slash])
            let db = String(rest[rest.index(after: slash)...])
            database = db.isEmpty ? nil : db
        }
        if let at = hostPort.lastIndex(of: "@") { hostPort = String(hostPort[hostPort.index(after: at)...]) }
        // Only the first host of a multi-host list.
        if let comma = hostPort.firstIndex(of: ",") { hostPort = String(hostPort[..<comma]) }
        var host = hostPort, port: Int?
        if hostPort.hasPrefix("["), let close = hostPort.firstIndex(of: "]") {   // IPv6
            host = String(hostPort[hostPort.index(after: hostPort.startIndex)..<close])
            let after = hostPort[hostPort.index(after: close)...]
            if after.hasPrefix(":") { port = Int(after.dropFirst()) }
        } else if let colon = hostPort.lastIndex(of: ":") {
            host = String(hostPort[..<colon]); port = Int(hostPort[hostPort.index(after: colon)...])
        }
        guard !host.isEmpty else { return nil }
        if port == nil, https { port = 8443 }
        return (host, port, database, https)
    }

    // MARK: Finding sources

    public static func sources(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                               projectRoot: String?) -> [JetBrainsSource] {
        let fm = FileManager.default
        func hasFile(_ dir: URL) -> Bool { fm.fileExists(atPath: dir.appendingPathComponent("dataSources.xml").path) }
        var result: [JetBrainsSource] = []

        let jb = home.appendingPathComponent("Library/Application Support/JetBrains")
        let entries = (try? fm.contentsOfDirectory(atPath: jb.path)) ?? []
        for product in ["DataGrip", "PhpStorm"] {
            let versions: [(String, [Int])] = entries.compactMap { e in
                guard e.hasPrefix(product) else { return nil }
                let v = String(e.dropFirst(product.count))
                let nums = v.split(separator: ".").compactMap { Int($0) }
                guard !nums.isEmpty, nums.count == v.split(separator: ".").count else { return nil }
                return (e, nums)
            }.sorted { $0.1.lexicographicallyPrecedes($1.1) }
            // Newest version that actually has data sources; older ones are not consulted.
            guard let newest = versions.last else { continue }
            let options = jb.appendingPathComponent(newest.0).appendingPathComponent("options")
            if hasFile(options) {
                let version = String(newest.0.dropFirst(product.count))
                result.append(JetBrainsSource(title: "\(product) \(version) — Global", directory: options))
            }
        }
        if let root = projectRoot {
            let idea = URL(fileURLWithPath: root).appendingPathComponent(".idea")
            if hasFile(idea) { result.append(JetBrainsSource(title: "This project", directory: idea)) }
        }
        let projects = home.appendingPathComponent("DataGripProjects")
        for name in ((try? fm.contentsOfDirectory(atPath: projects.path)) ?? []).sorted() where !name.hasPrefix(".") {
            let idea = projects.appendingPathComponent(name).appendingPathComponent(".idea")
            if hasFile(idea) { result.append(JetBrainsSource(title: "DataGrip project \(name)", directory: idea)) }
        }
        return result
    }

    public static func candidates(in source: JetBrainsSource) -> [JetBrainsCandidate] {
        guard let shared = try? Data(contentsOf: source.directory.appendingPathComponent("dataSources.xml")) else { return [] }
        let local = try? Data(contentsOf: source.directory.appendingPathComponent("dataSources.local.xml"))
        return (try? parse(dataSources: shared, local: local)) ?? []
    }

    // MARK: Duplicates

    public static func isDuplicate(_ c: ConnectionConfig, of existing: [ConnectionConfig]) -> Bool {
        existing.contains { e in
            guard e.kind == c.kind, e.host.lowercased() == c.host.lowercased(), e.port == c.port else { return false }
            if c.auth == .vault || e.auth == .vault {
                return c.auth == e.auth && c.vault?.secret == e.vault?.secret
                    && (e.database ?? "") == (c.database ?? "")
            }
            return e.user == c.user && (e.database ?? "") == (c.database ?? "")
        }
    }
}

// MARK: - Minimal XML tree

private final class XMLNode {
    let name: String
    var attrs: [String: String]
    var text = ""
    var kids: [XMLNode] = []
    init(name: String, attrs: [String: String]) { self.name = name; self.attrs = attrs }
    func child(_ n: String) -> XMLNode? { kids.first { $0.name == n } }
    func children(named n: String) -> [XMLNode] { kids.filter { $0.name == n } }
}

private extension String { var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) } }

private final class DataSourcesParser: NSObject, XMLParserDelegate {
    private var stack: [XMLNode] = []
    private var found: [XMLNode] = []

    /// Returns every `<data-source>` element in the document (with children).
    static func parse(_ data: Data) throws -> [XMLNode] {
        let p = DataSourcesParser()
        let xp = XMLParser(data: data)
        xp.delegate = p
        xp.shouldResolveExternalEntities = false
        guard xp.parse() else { throw xp.parserError ?? CocoaError(.fileReadCorruptFile) }
        return p.found
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        let n = XMLNode(name: name, attrs: attributes)
        stack.last?.kids.append(n)
        stack.append(n)
    }
    func parser(_ parser: XMLParser, foundCharacters s: String) { stack.last?.text += s }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard let n = stack.popLast() else { return }
        if n.name == "data-source" { found.append(n) }
    }
}
