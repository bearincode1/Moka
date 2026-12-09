import SwiftUI
import MokaCore
import MokaTasks

struct TaskManagerSettingsView: View {
    @ObservedObject var model: SettingsModel
    @State private var token = ""
    @State private var message = ""
    @State private var tokenConfigured = false
    @State private var working = false
    @State private var boards: [JiraBoard] = []
    @State private var loadingBoards = false
    @State private var boardMessage = ""

    var body: some View {
        SettingsPage {
            SettingsSection("Jira connection") {
                SettingsSwitch("Enable Jira board", caption: "Choose a Scrum board; Task Manager shows its active sprint issues.",
                               isOn: model.binding(.jiraIntegration))
                SettingsRow("Site URL") { FieldText("https://company.atlassian.net", text: $model.settings.jiraSiteURL, label: "Site URL") }
                SettingsRow("Project key") { FieldText("APP", text: $model.settings.jiraProjectKey, label: "Project key") }
            }
            SettingsSection("Credentials") {
                SettingsRow("Account email") { FieldText("Account email", text: $model.settings.jiraAccountEmail) }
                SettingsRow("API token", caption: tokenConfigured ? "A token is saved in Keychain. Enter one to replace it." : nil) {
                    FieldText(tokenConfigured ? "Saved (enter to replace)" : "API token", text: $token, label: "API token", secure: true)
                        .id(tokenConfigured)   // the placeholder is set when the box is built
                }
                HStack(spacing: UI.Space.s) {
                    KitButton("Save Token to Keychain") { saveToken() }
                        .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    KitButton("Test Connection") { testConnection() }
                        .disabled(working)
                    KitButton("Disconnect") { disconnect() }
                        .disabled(!tokenConfigured)
                }
                if !message.isEmpty { SettingsNote(message, color: message == "Connected to Jira." ? UI.Status.success : nil) }
            }
            SettingsSection("Board selection") {
                SettingsRow("Scrum board", controlWidth: nil) {
                    HStack(spacing: UI.Space.s) {
                        SettingsChoice(options: [(nil as Int?, "Select a board")] + boards.map { (Optional($0.id), $0.name) },
                                       selection: $model.settings.jiraBoardID, label: "Scrum board")
                            .frame(width: 220)
                        KitButton(loadingBoards ? "Loading…" : "Load Boards") { loadBoards() }
                            .disabled(loadingBoards || working)
                    }
                }
                if !boardMessage.isEmpty { SettingsNote(boardMessage) }
            }
            SettingsSection("Map Jira statuses") {
                SettingsNote("Enter the Jira status names or IDs used by this project. Separate multiple values with commas.")
                ForEach(TaskStatus.allCases) { status in
                    SettingsRow(status.title) {
                        FieldText(defaultMapping(status), text: mappingBinding(for: status), label: status.title, commitsOnEnd: true)
                    }
                }
            }
        }
        .task { refreshTokenState() }
        .onChange(of: model.settings.jiraSiteURL) { _, _ in clearBoardSelection() }
        .onChange(of: model.settings.jiraAccountEmail) { _, _ in clearBoardSelection() }
        .onChange(of: model.settings.jiraProjectKey) { _, _ in clearBoardSelection() }
    }

    private func defaultMapping(_ status: TaskStatus) -> String {
        switch status {
        case .todo: return "To Do, Open, Backlog"
        case .inProgress: return "In Progress, Selected for Development"
        case .review: return "Review, Code Review"
        case .done: return "Done, Resolved, Closed"
        }
    }

    private func mappingBinding(for status: TaskStatus) -> Binding<String> {
        Binding(get: {
            model.settings.jiraStatusMapping.filter { $0.value == status.rawValue }.keys.sorted().joined(separator: ", ")
        }, set: { value in
            model.settings.jiraStatusMapping = model.settings.jiraStatusMapping.filter { $0.value != status.rawValue }
            for name in value.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }).filter({ !$0.isEmpty }) {
                model.settings.jiraStatusMapping[name] = status.rawValue
            }
        })
    }

    private func refreshTokenState() {
        let site = model.settings.jiraSiteURL
        let email = model.settings.jiraAccountEmail
        tokenConfigured = (try? JiraCredentialStore.load(site: site, account: email)) != nil
    }

    private func clearBoardSelection() {
        model.settings.jiraBoardID = nil
        boards = []
        boardMessage = "Reload Scrum boards for the updated Jira site, account, or project."
    }

    private func loadBoards() {
        loadingBoards = true
        boardMessage = ""
        let settings = model.settings
        let enteredToken = token
        Task { @MainActor in
            defer { loadingBoards = false }
            do {
                let config = try JiraConfiguration(settings: settings)
                let credential: String?
                if enteredToken.isEmpty {
                    credential = try JiraCredentialStore.load(site: settings.jiraSiteURL, account: settings.jiraAccountEmail)
                } else {
                    credential = enteredToken
                }
                guard let credential, !credential.isEmpty else {
                    throw TaskProviderError.unavailable("Save an API token or enter one before loading boards.")
                }
                let client = JiraClient(configuration: config, token: credential)
                let loaded = try await client.boards(projectKey: config.projectKey)
                let previousID = model.settings.jiraBoardID
                boards = loaded
                if let previousID, !loaded.contains(where: { $0.id == previousID }) {
                    model.settings.jiraBoardID = nil
                    boardMessage = "The previously selected board is unavailable. Select a Scrum board."
                } else if let previousID {
                    model.settings.jiraBoardID = previousID
                    boardMessage = "Loaded \(loaded.count) Scrum board\(loaded.count == 1 ? "" : "s")."
                } else {
                    boardMessage = loaded.isEmpty ? "No Scrum boards were found for this project." : "Choose the Scrum board used for this project."
                }
            } catch {
                boards = []
                boardMessage = error.localizedDescription
            }
        }
    }

    private func saveToken() {
        guard model.settings.jiraSiteURL.contains(".atlassian.net"), !model.settings.jiraAccountEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            message = "Enter a Jira Cloud site URL and account email first."
            return
        }
        do {
            try JiraCredentialStore.save(token.trimmingCharacters(in: .whitespacesAndNewlines),
                                         site: model.settings.jiraSiteURL, account: model.settings.jiraAccountEmail)
            token = ""
            tokenConfigured = true
            message = "Jira API token saved in Keychain."
        } catch { message = error.localizedDescription }
    }

    private func disconnect() {
        do {
            try JiraCredentialStore.delete(site: model.settings.jiraSiteURL, account: model.settings.jiraAccountEmail)
            tokenConfigured = false
            token = ""
            message = "Jira disconnected."
        } catch { message = error.localizedDescription }
    }

    private func testConnection() {
        working = true
        message = "Connecting…"
        let settings = model.settings
        Task { @MainActor in
            defer { working = false }
            do {
                let config = try JiraConfiguration(settings: settings)
                let credential: String?
                if token.isEmpty { credential = try JiraCredentialStore.load(site: settings.jiraSiteURL, account: settings.jiraAccountEmail) }
                else { credential = token }
                guard let credential, !credential.isEmpty else { throw TaskProviderError.unavailable("Save an API token or enter one before testing.") }
                let client = JiraClient(configuration: config, token: credential)
                try await client.checkConnection()
                message = "Connected to Jira."
                refreshTokenState()
            } catch { message = error.localizedDescription }
        }
    }
}
