import Foundation
import Network

/// Calls `onReconnect` when the network comes back after being down, so queued
/// changes in the outbox are sent without waiting for the next app launch.
@MainActor
final class ConnectivityMonitor {
    private let monitor = NWPathMonitor()
    private var isOnline: Bool?
    private var onReconnect: (@MainActor () -> Void)?

    func start(onReconnect: @escaping @MainActor () -> Void) {
        self.onReconnect = onReconnect
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in self?.update(online: online) }
        }
        monitor.start(queue: DispatchQueue(label: "DaneTasks.ConnectivityMonitor"))
    }

    private func update(online: Bool) {
        // The first update only reports the current state. Launch already
        // refreshes, so only a later offline -> online change triggers a sync.
        let wasOnline = isOnline
        isOnline = online
        if online, wasOnline == false {
            onReconnect?()
        }
    }
}
