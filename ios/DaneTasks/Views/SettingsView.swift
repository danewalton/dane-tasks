import DaneTasksKit
import SwiftUI
import UIKit
import UserNotifications

/// Connection to the server, notifications, sync status, and Apple Reminders import.
struct SettingsView: View {
    @Environment(TaskStore.self) private var store
    @Environment(AppSettings.self) private var settings
    @Environment(PushRegistrar.self) private var push

    @State private var serverURL = ""
    @State private var token = ""
    @State private var saveMessage: String?
    @State private var saveFailed = false
    @State private var isConfirmingRemoveToken = false
    @State private var isTestingPush = false
    @State private var testPushResult: String?
    @State private var isImporting = false

    var body: some View {
        Form {
            connectionSection
            notificationsSection
            syncSection
            importSection
            aboutSection
        }
        .scrollDismissesKeyboard(.interactively)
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
        .confirmationDialog("Remove the saved token?", isPresented: $isConfirmingRemoveToken, titleVisibility: .visible) {
            Button("Remove Token", role: .destructive) {
                do { try settings.removeToken() }
                catch {
                    store.alertMessage = error.localizedDescription
                    return
                }
                saveMessage = nil
                Haptics.warning()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You will need to enter it again to reconnect.")
        }
    }

    // MARK: - Connection

    private var status: (title: String, detail: String, color: Color) {
        let host = URL(string: settings.serverURL)?.host() ?? settings.serverURL
        guard settings.isConfigured else {
            return ("Not connected", "Add your server address and token below.", Color(.systemGray))
        }
        if store.syncError != nil {
            return ("Can't reach the server", host, .orange)
        }
        if store.lastSyncAt == nil && store.isRefreshing {
            return ("Connecting…", host, .orange)
        }
        return ("Connected", host, .green)
    }

    @ViewBuilder
    private var connectionSection: some View {
        Section {
            let status = status
            HStack(spacing: 12) {
                StatusDot(color: status.color)
                VStack(alignment: .leading, spacing: 2) {
                    Text(status.title)
                        .font(.headline)
                    Text(status.detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)

            HStack(spacing: 12) {
                SettingsIcon(symbol: "globe", color: .blue)
                TextField("Server address", text: $serverURL, prompt: Text("https://tasks.example.com"))
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }

            HStack(spacing: 12) {
                SettingsIcon(symbol: "key.fill", color: .gray)
                SecureField(
                    "Access token",
                    text: $token,
                    prompt: Text(settings.hasToken ? "Saved. Type to replace it" : "Paste your access token")
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            }

            if settings.hasToken {
                Button("Remove Token", role: .destructive) {
                    isConfirmingRemoveToken = true
                }
            }
        } header: {
            Text("Connection")
        } footer: {
            Text("Your token stays on this iPhone and is never shown again. Leave the token empty to keep the one you saved.")
        }

        Section {
            Button { save() } label: {
                Text("Save").fontWeight(.semibold).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(serverURL.trimmingCharacters(in: .whitespaces).isEmpty)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets())
            if let saveMessage {
                Label(saveMessage, systemImage: saveFailed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(saveFailed ? Color.red : Color.green)
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
    }

    private func save() {
        if let error = settings.save(serverURL: serverURL, token: token) {
            saveMessage = error
            saveFailed = true
            Haptics.warning()
            return
        }
        serverURL = settings.serverURL
        token = ""
        saveMessage = "Saved."
        saveFailed = false
        Haptics.success()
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
            LabeledContent {
                StatusValue(text: permissionText.text, color: permissionText.color)
            } label: {
                SettingsLabel(title: "Notifications", symbol: "bell.badge.fill", color: .red)
            }
            LabeledContent {
                StatusValue(text: registrationText.text, color: registrationText.color)
            } label: {
                SettingsLabel(title: "This iPhone", symbol: "iphone", color: .gray)
            }
            if let error = push.lastError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            if push.authorization == .denied {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    SettingsLabel(title: "Open iOS Settings", symbol: "gearshape.fill", color: .gray)
                }
            } else {
                Button {
                    Task { await push.requestPermissionAndRegister() }
                } label: {
                    SettingsLabel(title: "Turn On Notifications", symbol: "bell.fill", color: .red)
                }
            }
            Button {
                sendTestPush()
            } label: {
                HStack {
                    SettingsLabel(title: "Send a Test Notification", symbol: "paperplane.fill", color: .blue)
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
            Text("Apps you run from Xcode use Apple's test notification service. TestFlight and App Store apps use the live one.")
        }
    }

    private var permissionText: (text: String, color: Color) {
        switch push.authorization {
        case .authorized: ("On", .green)
        case .provisional: ("On, delivered quietly", .green)
        case .ephemeral: ("On for now", .green)
        case .denied: ("Off", .red)
        case .notDetermined: ("Not set up yet", Color(.systemGray))
        @unknown default: ("Unknown", Color(.systemGray))
        }
    }

    private var registrationText: (text: String, color: Color) {
        if push.isRegisteredWithServer { return ("Ready for reminders", .green) }
        if push.deviceToken != nil { return ("Almost ready", .orange) }
        return ("Not ready yet", Color(.systemGray))
    }

    private func sendTestPush() {
        isTestingPush = true
        testPushResult = nil
        Task { @MainActor in
            defer { isTestingPush = false }
            do {
                let result = try await store.api.sendTestPush()
                testPushResult = Self.testPushSummary(result)
                if result.sent > 0 { Haptics.success() } else { Haptics.warning() }
            } catch let error as APIError where error.code == "apns_disabled" {
                testPushResult = "Notifications are turned off on the server."
                Haptics.warning()
            } catch let error as APIError {
                testPushResult = error.userMessage
                Haptics.warning()
            } catch {
                testPushResult = error.localizedDescription
                Haptics.warning()
            }
        }
    }

    private static func testPushSummary(_ result: TestPushResult) -> String {
        var parts: [String] = []
        if result.sent > 0 {
            parts.append(result.sent == 1 ? "Sent to 1 device." : "Sent to \(result.sent) devices.")
        }
        if result.failed > 0 {
            parts.append(result.failed == 1 ? "1 device could not be reached." : "\(result.failed) devices could not be reached.")
        }
        if result.removed > 0 {
            parts.append(result.removed == 1 ? "1 old device was removed." : "\(result.removed) old devices were removed.")
        }
        return parts.isEmpty ? "No devices are set up for notifications yet." : parts.joined(separator: " ")
    }

    // MARK: - Sync

    private var syncSection: some View {
        Section {
            if let lastSyncAt = store.lastSyncAt {
                LabeledContent {
                    Text(lastSyncAt.formatted(date: .abbreviated, time: .shortened))
                } label: {
                    SettingsLabel(title: "Last synced", symbol: "clock.fill", color: .gray)
                }
            }
            if let syncError = store.syncError {
                Text(syncError)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            LabeledContent {
                Text("\(store.outbox.count)")
            } label: {
                SettingsLabel(title: "Waiting to send", symbol: "tray.and.arrow.up.fill", color: .orange)
            }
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
                    SettingsLabel(title: "Sync Now", symbol: "arrow.triangle.2.circlepath", color: .green)
                    if store.isRefreshing {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(store.isRefreshing || !settings.isConfigured)
        } header: {
            Text("Sync")
        } footer: {
            if !store.outbox.isEmpty {
                Text("Changes made without a connection are kept on this iPhone and sent when the server can be reached.")
            }
        }
    }

    private func describe(_ mutation: PendingMutation) -> String {
        let title = mutation.itemID.flatMap { store.state.item(id: $0)?.title } ?? "task"
        switch mutation {
        case .complete:
            return "Mark done: \(title)"
        case .snooze:
            return "Remind later: \(title)"
        case .capture(let request, _):
            return "New task: \(request.text)"
        }
    }

    // MARK: - Import

    private var importSection: some View {
        Section {
            Button {
                isImporting = true
            } label: {
                SettingsLabel(title: "Import from Apple Reminders…", symbol: "checklist", color: .orange)
            }
            .disabled(!settings.isConfigured)
        } header: {
            Text("Apple Reminders")
        } footer: {
            Text("Copies the open reminders from one list into your Inbox. Importing again from this iPhone skips reminders it already copied. If iCloud has been reset, the app was reinstalled, or you import from another device, the same reminder can be copied twice.")
        }
    }

    // MARK: - About

    private var aboutSection: some View {
        Section {
            LabeledContent {
                Text(versionText)
            } label: {
                SettingsLabel(title: "Version", symbol: "info.circle.fill", color: .gray)
            }
        } header: {
            Text("About")
        }
    }

    private var versionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(version) (\($0))" } ?? version
    }
}

// MARK: - Pieces

/// A white symbol on a colored rounded square, like the system Settings app.
private struct SettingsIcon: View {
    let symbol: String
    let color: Color
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 28

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.55, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.25, style: .continuous).fill(color.gradient))
            .accessibilityHidden(true)
    }
}

private struct SettingsLabel: View {
    let title: String
    let symbol: String
    let color: Color

    var body: some View {
        HStack(spacing: 12) {
            SettingsIcon(symbol: symbol, color: color)
            Text(title)
        }
    }
}

private struct StatusDot: View {
    let color: Color

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 10, height: 10)
            .accessibilityHidden(true)
    }
}

private struct StatusValue: View {
    let text: String
    let color: Color

    var body: some View {
        HStack(spacing: 6) {
            StatusDot(color: color)
            Text(text)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

#Preview {
    NavigationStack {
        SettingsView()
    }
    .appEnvironment(.preview())
}
