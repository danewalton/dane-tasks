import DaneTasksKit
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let daneOrganization = UTType(exportedAs: "com.danetasks.organization")
}

struct OrganizationDrag: Codable {
    enum Kind: String, Codable { case task, list }
    let kind: Kind
    let id: String

    var itemProvider: NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.daneOrganization.identifier, visibility: .all) { completion in
            do {
                completion(try JSONEncoder().encode(self), nil)
            } catch {
                completion(nil, error)
            }
            return nil
        }
        return provider
    }

    @MainActor
    static func receive(_ providers: [NSItemProvider], store: TaskStore, perform: @escaping @MainActor (OrganizationDrag) -> Void) {
        guard providers.count == 1, let provider = providers.first, !store.isOrganizing else { return }
        provider.loadDataRepresentation(forTypeIdentifier: UTType.daneOrganization.identifier) { data, error in
            Task { @MainActor in
                do {
                    if let error { throw error }
                    guard let data else {
                        store.alertMessage = "Could not read the dragged task or list. Try dragging it again."
                        return
                    }
                    perform(try JSONDecoder().decode(OrganizationDrag.self, from: data))
                } catch {
                    store.alertMessage = "Could not read the dragged task or list: \(error.localizedDescription)"
                }
            }
        }
    }
}

extension View {
    @ViewBuilder
    func taskDragSource(_ item: TaskItem) -> some View {
        if item.isPlaceholder {
            self
        } else {
            itemProvider { OrganizationDrag(kind: .task, id: item.id).itemProvider }
        }
    }
}

/// A persistent full-width target, including when a section is empty or collapsed.
struct TaskDropRow: View {
    let title: String

    var body: some View {
        Label(title, systemImage: "arrow.down.to.line")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            .accessibilityHint("Drop a task here to move it to the end of this group")
    }
}
