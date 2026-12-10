import Foundation
import Security

struct VaultCredentials: Sendable, Equatable {
    var username: String
    var password: String
    /// When Vault's lease on these credentials ends (nil: Vault gave no lease, so they are never saved).
    var expires: Date? = nil
}

/// Fetches database credentials from HashiCorp Vault. Nothing is cached here; `VaultCredentialCache` keeps leased users in the Keychain.
enum VaultClient {
    static let loginMessage = "Your Vault login has expired. Run `vault login`, then reconnect."

    /// An in-memory session: Vault responses (credentials) must never reach the shared disk cache.
    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: config)
    }

    static func credentials(_ s: VaultSettings,
                            environment: [String: String] = ProcessInfo.processInfo.environment,
                            session: URLSession = makeSession(), now: Date = Date()) async throws -> VaultCredentials {
        guard let token = token(s, environment: environment) else { throw DatabaseError.message(loginMessage) }
        let address = trimmed(s.address).isEmpty ? trimmed(environment["VAULT_ADDR"] ?? "") : trimmed(s.address)
        guard !address.isEmpty else { throw DatabaseError.message("Vault: no address. Set one or export VAULT_ADDR.") }
        let path = trimmed(s.secret).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: address.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/" + path) else {
            throw DatabaseError.message("Vault: invalid address or secret path.")
        }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue(token, forHTTPHeaderField: "X-Vault-Token")
        if !trimmed(s.namespace).isEmpty { request.setValue(trimmed(s.namespace), forHTTPHeaderField: "X-Vault-Namespace") }

        let delegate = !trimmed(s.caCertificate).isEmpty
            ? try SessionDelegate(path: expand(trimmed(s.caCertificate))) : SessionDelegate(certificates: [], caPath: nil)
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request, delegate: delegate) }
        catch {
            if let path = delegate.untrustedCA { throw DatabaseError.message("Vault: the server certificate is not trusted by \(path).") }
            throw DatabaseError.message("Vault: \(error.localizedDescription)")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let errors = (root?["errors"] as? [String])?.filter { !$0.isEmpty }.joined(separator: ", ") ?? ""
        if status == 403 { throw DatabaseError.message(errors.isEmpty ? loginMessage : loginMessage + " (Vault: \(errors))") }
        guard (200..<300).contains(status) else {
            throw DatabaseError.message("Vault: " + (errors.isEmpty ? "HTTP \(status)" : errors))
        }
        guard let top = root?["data"] as? [String: Any] else { throw DatabaseError.message("Vault: response has no data.") }
        let (userKey, passKey) = s.secretType == .dynamicRole ? ("username", "password") : (s.usernameKey, s.passwordKey)
        let fields = (s.secretType == .keyValue ? top["data"] as? [String: Any] : nil) ?? top
        guard let user = fields[userKey] as? String, let pass = fields[passKey] as? String else {
            throw DatabaseError.message("Vault: the secret has no \"\(userKey)\" and \"\(passKey)\" fields.")
        }
        let lease = (root?["lease_duration"] as? NSNumber)?.doubleValue ?? 0
        return VaultCredentials(username: user, password: pass, expires: lease > 0 ? now.addingTimeInterval(lease) : nil)
    }

    private static func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
    private static func expand(_ path: String) -> String { (path as NSString).expandingTildeInPath }

    private static func token(_ s: VaultSettings, environment: [String: String]) -> String? {
        if let t = environment["VAULT_TOKEN"].map(trimmed), !t.isEmpty { return t }
        let file = trimmed(s.tokenFile).isEmpty ? "~/.vault-token" : trimmed(s.tokenFile)
        guard let text = try? String(contentsOfFile: expand(file), encoding: .utf8) else { return nil }
        let t = trimmed(text)
        return t.isEmpty ? nil : t
    }

    /// Refuses redirects to another host (the token must not leave the Vault server), and, with a CA file,
    /// trusts the server only when its chain validates against those certificates.
    final class SessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let certificates: [SecCertificate]
        let caPath: String?
        private let lock = NSLock()
        private var _untrustedCA: String?
        /// The CA file path when the server's certificate failed validation against it.
        var untrustedCA: String? { lock.lock(); defer { lock.unlock() }; return _untrustedCA }

        init(certificates: [SecCertificate], caPath: String?) {
            self.certificates = certificates; self.caPath = caPath
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            // The token header travels with the redirect: follow only to the same scheme, host and port.
            func origin(_ u: URL?) -> String? {
                guard let u, let host = u.host?.lowercased(), let scheme = u.scheme?.lowercased() else { return nil }
                return "\(scheme)://\(host):\(u.port.map(String.init) ?? "")"
            }
            let from = origin(response.url)
            completionHandler(from != nil && from == origin(request.url) ? request : nil)
        }

        convenience init(path: String) throws {
            guard let pem = try? String(contentsOfFile: path, encoding: .utf8) else {
                throw DatabaseError.message("Vault: cannot read the CA certificate at \(path).")
            }
            var found: [SecCertificate] = []
            for block in pem.components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst() {
                let body = block.components(separatedBy: "-----END CERTIFICATE-----")[0]
                    .components(separatedBy: .whitespacesAndNewlines).joined()
                if let der = Data(base64Encoded: body), let cert = SecCertificateCreateWithData(nil, der as CFData) { found.append(cert) }
            }
            if found.isEmpty, let der = try? Data(contentsOf: URL(fileURLWithPath: path)),
               let cert = SecCertificateCreateWithData(nil, der as CFData) { found.append(cert) }
            guard !found.isEmpty else { throw DatabaseError.message("Vault: no certificate found in \(path).") }
            self.init(certificates: found, caPath: path)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            guard !certificates.isEmpty, challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
                  let trust = challenge.protectionSpace.serverTrust else {
                completionHandler(.performDefaultHandling, nil); return
            }
            SecTrustSetAnchorCertificates(trust, certificates as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            var error: CFError?
            if SecTrustEvaluateWithError(trust, &error) { completionHandler(.useCredential, URLCredential(trust: trust)) }
            else {
                lock.lock(); _untrustedCA = caPath; lock.unlock()
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }
    }
}
