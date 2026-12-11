import DaneTasksKit
import SwiftUI
import UIKit
import UserNotifications

/// Server address, API token (Keychain), push status, test push, and sync status.
struct SettingsView: View {
    @Environment(TaskStore.self) private var store
    @Environment(AppSettings.self) private var settings
    @Environment(PushRegistrar.self) private var push

    @State private var serverURL = ""
    @State private var token = ""
    @State private var saveMessage: String?
    @State private var isTestingPush = false
    @State private var testPushResult: String?
    @State private var isImporting = false

    var body: some View {
        Form {
            serverSection
            notificationsSection
            syncSection
            importSection
        }
        .navigationTitle("Settings")
        .onAppear {
            serverURL = settings.serverURL
        }
        .task {
            await push.refreshAuthorization()
        }
        .sheet(isPresented: $isImporting) {
            ReminderImportView()
        }
    }

    // MARK: - Server

    private var serverSection: some View {
        Section {
            TextField("https://tasks.example.com", text: $serverURL)
                .keyboardType(.URL)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            SecureField(settings.hasToken ? "Token saved in Keychain" : "API token", text: $token)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Save") { save() }
                .disabled(serverURL.trimmingCharacters(in: .whitespaces).isEmpty)
            if settings.hasToken {
                Button("Remove Token", role: .destructive) {
                    settings.removeToken()
                    saveMessage = nil
                }
            }
            if let saveMessage {
                Text(saveMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Server")
        } footer: {
            Text("The token is stored only in the Keychain on this iPhone. Leave the token field empty to keep the saved one.")
        }
    }

    private func save() {
        if let error = settings.save(serverURL: serverURL, token: token) {
            saveMessage = error
            return
        }
        serverURL = settings.serverURL
        token = ""
        saveMessage = "Saved."
        Task {
            if settings.isConfigured {
                await push.requestPermissionAndRegister()
            }
            await store.refresh()
        }
    }

    // MARK: - Notifications

    private var notificationsSection: some View {
        Section {
            LabeledContent("Permission", value: permissionText)
            LabeledContent("This iPhone", value: registrationText)
            if let error = push.lastError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            if push.authorization == .denied {
                Button("Open iOS Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            } else {
                Button("Register for Notifications") {
                    Task { await push.requestPermissionAndRegister() }
                }
            }
            Button {
                sendTestPush()
            } label: {
                HStack {
                    Text("Send Test Push")
                    if isTestingPush {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(isTestingPush || !settings.isConfigured)
            if let testPushResult {
                Text(testPushResult)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Notifications")
        } footer: {
            Text("Debug builds register as sandbox, release and TestFlight builds as production.")
        }
    }

    private var permissionText: String {
        switch push.authorization {
        case .authorized: "Allowed"
        case .provisional: "Delivered quietly"
        case .ephemeral: "Temporary"
        case .denied: "Denied"
        case .notDetermined: "Not asked yet"
        @unknown default: "Unknown"
        }
    }

    private var registrationText: String {
        if push.isRegisteredWithServer { return "Registered" }
        if push.deviceToken != nil { return "Token not sent yet" }
        return "No push token"
    }

    private func sendTestPush() {
        isTestingPush = true
        testPushResult = nil
        Task { @MainActor in
            defer { isTestingPush = false }
            do {
                let result = try await store.api.sendTestPush()
                testPushResult = "Sent: \(result.sent), failed: \(result.failed), removed: \(result.removed)"
            } catch let error as APIError where error.code == "apns_disabled" {
                testPushResult = "Push is turned off on the server (APNs is not configured)."
            } catch let error as APIError {
                testPushResult = error.userMessage
            } catch {
                testPushResult = error.localizedDescription
            }
        }
    }

    // MARK: - Sync

    private var syncSection: some View {
        Section {
            if let lastSyncAt = store.lastSyncAt {
                LabeledContent("Last Sync", value: lastSyncAt.formatted(date: .abbreviated, time: .shortened))
            }
            if let syncError = store.syncError {
                Text(syncError)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            LabeledContent("Waiting to Send", value: "\(store.outbox.count)")
            ForEach(store.outbox) { entry in
                VStack(alignment: .leading, spacing: 2) {
                    Text(describe(entry.mutation))
                    if let lastError = entry.lastError {
                        Text(lastError)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Button {
                Task { await store.refresh() }
            } label: {
                HStack {
                    Text("Sync Now")
                    if store.isRefreshing {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(store.isRefreshing || !settings.isConfigured)
        } header: {
            Text("Sync")
        }
    }

    // MARK: - Import

    private var importSection: some View {
        Section {
            Button("Import from Apple Reminders…") { isImporting = true }
                .disabled(!settings.isConfigured)
        } header: {
            Text("Apple Reminders")
        } footer: {
            Text("Copies the open reminders from one list into Inbox. Running it again from this iPhone skips reminders it already copied. After an iCloud resync, reinstalling Tasks, or importing from another device, the same reminder can be copied twice.")
        }
    }

    private func describe(_ mutation: PendingMutation) -> String {
        let title = mutation.itemID.flatMap { store.state.item(id: $0)?.title } ?? "item"
        switch mutation {
        case .complete:
            return "Complete: \(title)"
        case .snooze:
            return "Snooze: \(title)"
        case .capture(let request, _):
            return "Capture: \(request.text)"
        }
    }
}

#Preview {
    NavigationStack {
        SettingsView()
    }
    .appEnvironment(.preview())
}
