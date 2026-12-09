import DaneTasksKit
import SwiftUI

struct InboxView: View {
    @Environment(TaskStore.self) private var store
    @Environment(AppSettings.self) private var settings

    var body: some View {
        Group {
            if let inbox = store.state.inbox {
                ListContentView(listID: inbox.id)
            } else if store.isRefreshing {
                ProgressView("Loading…")
            } else if !settings.isConfigured {
                ContentUnavailableView(
                    "Not Connected",
                    systemImage: "network.slash",
                    description: Text("Add the server address and token in Settings.")
                )
            } else {
                ContentUnavailableView {
                    Label("No Data Yet", systemImage: "tray")
                } description: {
                    Text(store.syncError ?? "Pull to refresh.")
                } actions: {
                    Button("Try Again") { Task { await store.refresh() } }
                }
            }
        }
        .navigationTitle("Inbox")
        .captureButton()
    }
}

#Preview {
    NavigationStack {
        InboxView()
    }
    .appEnvironment(.preview())
}
