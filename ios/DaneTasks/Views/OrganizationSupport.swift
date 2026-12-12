import DaneTasksKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension UTType {
    static let daneOrganization = UTType(exportedAs: "com.danetasks.organization")
}

struct OrganizationDrag {
    enum Kind { case task, list, folder }
    let kind: Kind
    let id: String

    var dragItem: UIDragItem {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.daneOrganization.identifier, visibility: .ownProcess) { completion in
            completion(Data(id.utf8), nil)
            return nil
        }
        let item = UIDragItem(itemProvider: provider)
        item.localObject = self
        return item
    }
}

protocol OrganizationDrop: Equatable {
    var gapIndex: Int? { get }
    var depth: Int { get }
    var highlightedID: String? { get }
}

extension TaskDrop: OrganizationDrop {}
extension SidebarDrop: OrganizationDrop {}

enum OrganizationLayoutStyle: String {
    case list, blocks
}

enum OrganizationLayout {
    static let indent: CGFloat = 24
}

@MainActor
enum OrganizationSwipeActions {
    static func task(_ item: TaskItem, leading: Bool, store: TaskStore) -> UISwipeActionsConfiguration? {
        if leading {
            guard !item.isPlaceholder else { return nil }
            let action = UIContextualAction(style: .normal, title: item.isCompleted ? "Not Done" : "Done") { _, _, finish in
                Task { await store.setCompleted(!item.isCompleted, itemID: item.id); finish(true) }
            }
            action.image = UIImage(systemName: item.isCompleted ? "arrow.uturn.backward" : "checkmark")
            action.backgroundColor = .systemGreen
            return UISwipeActionsConfiguration(actions: [action])
        }
        let delete = UIContextualAction(style: .destructive, title: "Delete") { _, _, finish in
            Task { await store.deleteItem(id: item.id); finish(true) }
        }
        delete.image = UIImage(systemName: "trash")
        var actions = [delete]
        if !item.isPlaceholder && !item.isCompleted {
            let snooze = UIContextualAction(style: .normal, title: "1 Hour") { _, _, finish in
                Task { await store.snooze(itemID: item.id, .oneHour); finish(true) }
            }
            snooze.image = UIImage(systemName: "clock")
            snooze.backgroundColor = .systemOrange
            actions.append(snooze)
        }
        return UISwipeActionsConfiguration(actions: actions)
    }
}
