import Foundation
import Security

struct VaultCredentials: Sendable, Equatable {
    var username: String
    var password: String
}

/// Fetches database credentials from HashiCorp Vault. Nothing is cached or written to disk.
enum VaultClient {
    static let loginMessage = "Your Vault login has expired. Run `vault login`, then reconnect."

    static func credentials(_ s: VaultSettings,
                            environment: [String: String] = ProcessInfo.processInfo.environment,
                            session: URLSession = .shared) async throws -> VaultCredentials {
        guard let token = token(s, environment: environment) else { throw DatabaseError.message(loginMessage) }
        let address = trimmed(s.address).isEmpty ? trimmed(environment["VAULT_ADDR"] ?? "") : trimmed(s.address)
        guard !address.isEmpty else { throw DatabaseError.message("Vault: no address. Set one or export VAULT_ADDR.") }
        let path = trimmed(s.secret).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: address.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/" + path) else {
            throw DatabaseError.message("Vault: invalid address or secret path.")
        }
        var request = URLRequest(url: url)
        request.setValue(token, forHTTPHeaderField: "X-Vault-Token")
        if !trimmed(s.namespace).isEmpty { request.setValue(trimmed(s.namespace), forHTTPHeaderField: "X-Vault-Namespace") }

        var delegate: CADelegate?
        if !trimmed(s.caCertificate).isEmpty { delegate = try CADelegate(path: expand(trimmed(s.caCertificate))) }
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request, delegate: delegate) }
        catch { throw DatabaseError.message("Vault: \(error.localizedDescription)") }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 403 { throw DatabaseError.message(loginMessage) }
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard (200..<300).contains(status) else {
            let errors = (root?["errors"] as? [String])?.filter { !$0.isEmpty }.joined(separator: ", ") ?? ""
            throw DatabaseError.message("Vault: " + (errors.isEmpty ? "HTTP \(status)" : errors))
        }
        guard let top = root?["data"] as? [String: Any] else { throw DatabaseError.message("Vault: response has no data.") }
        let (userKey, passKey) = s.secretType == .dynamicRole ? ("username", "password") : (s.usernameKey, s.passwordKey)
        let fields = (s.secretType == .keyValue ? top["data"] as? [String: Any] : nil) ?? top
        guard let user = fields[userKey] as? String, let pass = fields[passKey] as? String else {
            throw DatabaseError.message("Vault: the secret has no \"\(userKey)\" and \"\(passKey)\" fields.")
        }
        return VaultCredentials(username: user, password: pass)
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

    /// Trusts the server only when its chain validates against the given PEM certificate.
    private final class CADelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let certificates: [SecCertificate]
        init(path: String) throws {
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
            certificates = found
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
                  let trust = challenge.protectionSpace.serverTrust else {
                completionHandler(.performDefaultHandling, nil); return
            }
            SecTrustSetAnchorCertificates(trust, certificates as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            var error: CFError?
            if SecTrustEvaluateWithError(trust, &error) { completionHandler(.useCredential, URLCredential(trust: trust)) }
            else { completionHandler(.cancelAuthenticationChallenge, nil) }
        }
    }
}
