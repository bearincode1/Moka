import Foundation
import Security
import MokaCore

public struct JiraConfiguration: Sendable {
    public var siteURL: URL
    public var accountEmail: String
    public var projectKey: String
    public var statusMapping: [String: TaskStatus]

    public init(siteURL: URL, accountEmail: String, projectKey: String, statusMapping: [String: TaskStatus]) {
        self.siteURL = siteURL
        self.accountEmail = accountEmail
        self.projectKey = projectKey
        self.statusMapping = statusMapping
    }

    public init(settings: AppSettings) throws {
        guard let url = URL(string: settings.jiraSiteURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "https", url.host?.hasSuffix(".atlassian.net") == true else {
            throw TaskProviderError.unavailable("Enter a Jira Cloud site using https://your-site.atlassian.net.")
        }
        let email = settings.jiraAccountEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = settings.jiraProjectKey.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let validProjectKey = !project.isEmpty && project.unicodeScalars.allSatisfy {
            ($0.value >= 65 && $0.value <= 90) || ($0.value >= 48 && $0.value <= 57) || $0.value == 95
        }
        guard !email.isEmpty, validProjectKey else {
            throw TaskProviderError.unavailable("Enter the Jira account email and project key in Settings.")
        }
        var mapping: [String: TaskStatus] = [:]
        for (statusID, rawStatus) in settings.jiraStatusMapping {
            guard let status = TaskStatus(rawValue: rawStatus), !statusID.isEmpty else { continue }
            mapping[statusID.lowercased()] = status
        }
        if mapping.isEmpty {
            for name in ["to do", "open", "backlog"] { mapping[name] = .todo }
            for name in ["in progress", "selected for development"] { mapping[name] = .inProgress }
            for name in ["review", "code review"] { mapping[name] = .review }
            for name in ["done", "resolved", "closed"] { mapping[name] = .done }
        }
        self.init(siteURL: url, accountEmail: email, projectKey: project, statusMapping: mapping)
    }
}

public enum JiraCredentialStore {
    private static let service = "Moka.jira"

    public static func save(_ token: String, site: String, account: String) throws {
        let query = baseQuery(site: site, account: account)
        let data = Data(token.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            let result = SecItemAdd(add as CFDictionary, nil)
            guard result == errSecSuccess else { throw keychainError(result) }
        } else if status != errSecSuccess {
            throw keychainError(status)
        }
    }

    public static func load(site: String, account: String) throws -> String? {
        var query = baseQuery(site: site, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var output: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &output)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = output as? Data else { throw keychainError(status) }
        return String(data: data, encoding: .utf8)
    }

    public static func delete(site: String, account: String) throws {
        let status = SecItemDelete(baseQuery(site: site, account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw keychainError(status) }
    }

    private static func baseQuery(site: String, account: String) -> [String: Any] {
        let stableAccount = "\(site.lowercased())|\(account.lowercased())"
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: stableAccount]
    }

    private static func keychainError(_ status: OSStatus) -> TaskProviderError {
        .unavailable("Could not access the Jira API token in Keychain (\(status)).")
    }
}
