import Foundation

// Where a drag would land, worked out from the row under the finger. The app
// draws the answer: a gap between rows (indented when it is inside a folder or
// section) or a highlighted name. Nothing is saved until the drop.

/// Which part of a row the finger is over.
public enum DropZone: Hashable, Sendable {
    case top, middle, bottom

    /// The top and bottom quarters insert; the middle targets the row's name
    /// when the row accepts drops into it, and otherwise splits in half.
    public static func at(y: Double, height: Double, allowsMiddle: Bool) -> DropZone {
        guard height > 0 else { return .middle }
        let fraction = min(max(y / height, 0), 1)
        if allowsMiddle {
            if fraction < 0.25 { return .top }
            if fraction > 0.75 { return .bottom }
            return .middle
        }
        return fraction < 0.5 ? .top : .bottom
    }
}

// MARK: - Lists sidebar

public struct SidebarRow: Hashable, Identifiable, Sendable {
    public enum Kind: Hashable, Sendable {
        case inbox
        case folder(isExpanded: Bool)
        /// `folderID` is nil at the top level.
        case list(folderID: String?)
    }

    public var id: String
    public var kind: Kind

    public init(id: String, kind: Kind) {
        self.id = id
        self.kind = kind
    }

    public var isTopLevel: Bool {
        switch kind {
        case .inbox: false
        case .folder: true
        case .list(let folderID): folderID == nil
        }
    }

    public var folderID: String? {
        if case .list(let folderID) = kind { return folderID }
        return nil
    }
}

public enum SidebarDragItem: Hashable, Sendable {
    case list(String)
    case folder(String)

    public var id: String {
        switch self {
        case .list(let id), .folder(let id): id
        }
    }
}

public struct SidebarDrop: Hashable, Sendable {
    public enum Action: Hashable, Sendable {
        /// Highlight the folder name; the list goes to the end of the folder.
        case intoFolder(String)
        /// Insert before `before` (nil = end) in the folder, or at the top level when `folderID` is nil.
        case insert(folderID: String?, before: String?)
    }

    public var action: Action
    /// Show the gap before this row index (`rows.count` = after the last row). Nil when a name is highlighted.
    public var gapIndex: Int?
    /// 0 = top level, 1 = inside a folder.
    public var depth: Int

    public var highlightedID: String? {
        if case .intoFolder(let id) = action { return id }
        return nil
    }
}

public enum SidebarDropResolver {
    /// Whether the middle of `row` is a name the dragged item can drop into.
    public static func acceptsInto(_ row: SidebarRow, dragging: SidebarDragItem) -> Bool {
        if case .list = dragging, case .folder = row.kind { return true }
        return false
    }

    /// - Parameter indented: the finger is right of the folder indent. It only
    ///   matters below the last list of a folder, where the gap can be inside
    ///   the folder or after it.
    public static func resolve(
        rows: [SidebarRow],
        dragging: SidebarDragItem,
        over index: Int,
        zone: DropZone,
        indented: Bool
    ) -> SidebarDrop? {
        guard rows.indices.contains(index) else { return nil }
        let row = rows[index]
        if row.id == dragging.id { return nil }
        if case .folder(let draggedFolder) = dragging, row.folderID == draggedFolder { return nil }

        switch row.kind {
        case .inbox:
            // Inbox is pinned first; anything dropped near it goes to the top of the custom lists.
            return topLevelGap(rows, at: firstTopLevelIndex(rows, from: index + 1))

        case .folder(let isExpanded):
            if zone == .middle, case .list = dragging {
                return SidebarDrop(action: .intoFolder(row.id), gapIndex: nil, depth: 0)
            }
            if zone == .top { return topLevelGap(rows, at: index) }
            let hasMembers = rows.indices.contains(index + 1) && rows[index + 1].folderID == row.id
            if isExpanded, hasMembers, case .list = dragging {
                return SidebarDrop(action: .insert(folderID: row.id, before: rows[index + 1].id), gapIndex: index + 1, depth: 1)
            }
            return topLevelGap(rows, at: firstTopLevelIndex(rows, from: index + 1))

        case .list(nil):
            return topLevelGap(rows, at: zone == .top ? index : index + 1)

        case .list(let folderID?):
            let headerIndex = rows[..<index].lastIndex { $0.id == folderID } ?? index
            let isLast = !(rows.indices.contains(index + 1) && rows[index + 1].folderID == folderID)
            if case .folder = dragging {
                // Folders stay at the top level: before this folder, or after it from its last list.
                return isLast && zone != .top
                    ? topLevelGap(rows, at: index + 1)
                    : topLevelGap(rows, at: headerIndex)
            }
            if zone == .top {
                return SidebarDrop(action: .insert(folderID: folderID, before: row.id), gapIndex: index, depth: 1)
            }
            if isLast && !indented {
                return topLevelGap(rows, at: index + 1)
            }
            let next = isLast ? nil : rows[index + 1].id
            return SidebarDrop(action: .insert(folderID: folderID, before: next), gapIndex: index + 1, depth: 1)
        }
    }

    /// A top-level gap before row `index`, inserting before the top-level entry there.
    private static func topLevelGap(_ rows: [SidebarRow], at index: Int) -> SidebarDrop {
        let before = rows.indices.contains(index) && rows[index].isTopLevel ? rows[index].id : nil
        return SidebarDrop(action: .insert(folderID: nil, before: before), gapIndex: index, depth: 0)
    }

    private static func firstTopLevelIndex(_ rows: [SidebarRow], from start: Int) -> Int {
        guard start < rows.count else { return rows.count }
        return rows[start...].firstIndex { $0.isTopLevel } ?? rows.count
    }
}

// MARK: - Tasks in one list

public struct TaskDropRow: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        /// A task. `sectionID` nil = unsectioned.
        case item(sectionID: String?, isCompleted: Bool)
        case section(isCollapsed: Bool)
        /// Another list's name; tasks dropped on it go to the end, without a section.
        case otherList
        /// Headings and help text: never a destination. Folders are here too.
        case inert
    }

    public var id: String
    public var kind: Kind

    public init(id: String, kind: Kind) {
        self.id = id
        self.kind = kind
    }

    var item: (sectionID: String?, isCompleted: Bool)? {
        if case .item(let sectionID, let isCompleted) = kind { return (sectionID, isCompleted) }
        return nil
    }
}

public struct TaskDrop: Hashable, Sendable {
    public enum Action: Hashable, Sendable {
        /// Insert in this list's group before `before` (nil = end of the group).
        case insert(sectionID: String?, before: String?)
        /// Highlight a section name: append to it.
        case appendToSection(String)
        /// Highlight another list's name: append there with no section.
        case appendToList(String)
    }

    public var action: Action
    public var gapIndex: Int?
    /// 0 = unsectioned, 1 = inside a section.
    public var depth: Int

    public var highlightedID: String? {
        switch action {
        case .insert: nil
        case .appendToSection(let id), .appendToList(let id): id
        }
    }
}

public enum TaskDropResolver {
    public static func acceptsInto(_ row: TaskDropRow) -> Bool {
        switch row.kind {
        case .section, .otherList: true
        case .item, .inert: false
        }
    }

    /// Rows are: unsectioned tasks, then each section heading followed by its
    /// tasks (none when collapsed), then anything else.
    public static func resolve(
        rows: [TaskDropRow],
        draggingID: String,
        draggingCompleted: Bool,
        over index: Int,
        zone: DropZone,
        indented: Bool = true
    ) -> TaskDrop? {
        guard rows.indices.contains(index) else { return nil }
        let row = rows[index]
        guard row.id != draggingID else { return nil }

        switch row.kind {
        case .inert:
            return nil
        case .otherList:
            return TaskDrop(action: .appendToList(row.id), gapIndex: nil, depth: 0)
        case .item(let sectionID, _):
            let candidate = zone == .top ? index : index + 1
            if sectionID != nil, !indented,
               zone == .bottom,
               !(rows.indices.contains(index + 1) && rows[index + 1].item?.sectionID == sectionID) {
                // Unsectioned tasks are always above the sections. Preview the actual
                // landing position there rather than an impossible flat gap below a section.
                let boundary = rows.firstIndex { if case .section = $0.kind { return true } else { return false } } ?? 0
                return gap(rows, section: nil, at: boundary, draggingCompleted: draggingCompleted)
            }
            return gap(rows, section: sectionID, at: candidate, draggingCompleted: draggingCompleted)
        case .section(let isCollapsed):
            switch zone {
            case .middle:
                return TaskDrop(action: .appendToSection(row.id), gapIndex: nil, depth: 1)
            case .top:
                // The end of the group above: the previous section, or the unsectioned tasks.
                let previous = rows[..<index].last { if case .section = $0.kind { return true } else { return false } }
                if let previous, case .section(true) = previous.kind {
                    return TaskDrop(action: .appendToSection(previous.id), gapIndex: nil, depth: 1)
                }
                return gap(rows, section: previous?.id, at: index, draggingCompleted: draggingCompleted)
            case .bottom:
                if isCollapsed { return TaskDrop(action: .appendToSection(row.id), gapIndex: nil, depth: 1) }
                return gap(rows, section: row.id, at: index + 1, draggingCompleted: draggingCompleted)
            }
        }
    }

    /// A gap in `section`'s group near row `candidate`, moved past rows whose
    /// done state differs, because open tasks always sort before done ones.
    private static func gap(_ rows: [TaskDropRow], section: String?, at candidate: Int, draggingCompleted: Bool) -> TaskDrop {
        let members = rows.indices.filter {
            guard let item = rows[$0].item else { return false }
            return item.sectionID == section
        }
        let groupEnd: Int
        if let last = members.last {
            groupEnd = last + 1
        } else if let section, let heading = rows.firstIndex(where: { $0.id == section }) {
            groupEnd = heading + 1
        } else {
            groupEnd = rows.firstIndex { if case .item = $0.kind { return false } else { return true } } ?? rows.count
        }
        let same = members.filter { rows[$0].item?.isCompleted == draggingCompleted }
        let index: Int
        if same.isEmpty {
            // Open tasks go before the first done one; done tasks go after the last open one.
            index = draggingCompleted
                ? (members.last.map { $0 + 1 } ?? groupEnd)
                : (members.first ?? groupEnd)
        } else if candidate <= same.first! {
            index = same.first!
        } else if candidate > same.last! {
            index = same.last! + 1
        } else {
            index = candidate
        }
        let before = same.contains(index) ? rows[index].id : nil
        return TaskDrop(action: .insert(sectionID: section, before: before), gapIndex: index, depth: section == nil ? 0 : 1)
    }
}
