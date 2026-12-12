import XCTest
@testable import DaneTasksKit

final class DropPlacementTests: XCTestCase {
    func testZones() {
        XCTAssertEqual(DropZone.at(y: 5, height: 40, allowsMiddle: true), .top)
        XCTAssertEqual(DropZone.at(y: 20, height: 40, allowsMiddle: true), .middle)
        XCTAssertEqual(DropZone.at(y: 35, height: 40, allowsMiddle: true), .bottom)
        XCTAssertEqual(DropZone.at(y: 19, height: 40, allowsMiddle: false), .top)
        XCTAssertEqual(DropZone.at(y: 21, height: 40, allowsMiddle: false), .bottom)
    }

    // Inbox, A, [Home: g, k], W, [Empty], [Shut (collapsed)]
    private let sidebar: [SidebarRow] = [
        SidebarRow(id: "inbox", kind: .inbox),
        SidebarRow(id: "a", kind: .list(folderID: nil)),
        SidebarRow(id: "home", kind: .folder(isExpanded: true)),
        SidebarRow(id: "g", kind: .list(folderID: "home")),
        SidebarRow(id: "k", kind: .list(folderID: "home")),
        SidebarRow(id: "w", kind: .list(folderID: nil)),
        SidebarRow(id: "empty", kind: .folder(isExpanded: true)),
        SidebarRow(id: "shut", kind: .folder(isExpanded: false)),
    ]

    private func list(_ index: Int, _ zone: DropZone, indented: Bool = false, dragging: SidebarDragItem = .list("w")) -> SidebarDrop? {
        SidebarDropResolver.resolve(rows: sidebar, dragging: dragging, over: index, zone: zone, indented: indented)
    }

    func testListOntoFolderNamesHighlightsIncludingEmptyAndCollapsed() {
        XCTAssertEqual(list(2, .middle)?.highlightedID, "home")
        XCTAssertEqual(list(6, .middle)?.action, .intoFolder("empty"))
        XCTAssertEqual(list(7, .middle)?.action, .intoFolder("shut"))
        XCTAssertNil(list(7, .middle)?.gapIndex)
    }

    func testListGapsInsideAndOutsideFolders() {
        XCTAssertEqual(list(2, .top), SidebarDrop(action: .insert(folderID: nil, before: "home"), gapIndex: 2, depth: 0))
        XCTAssertEqual(list(2, .bottom), SidebarDrop(action: .insert(folderID: "home", before: "g"), gapIndex: 3, depth: 1))
        XCTAssertEqual(list(3, .bottom), SidebarDrop(action: .insert(folderID: "home", before: "k"), gapIndex: 4, depth: 1))
        // Below a folder's last list: the finger's indent picks inside or outside.
        XCTAssertEqual(list(4, .bottom, indented: true), SidebarDrop(action: .insert(folderID: "home", before: nil), gapIndex: 5, depth: 1))
        XCTAssertEqual(list(4, .bottom, indented: false), SidebarDrop(action: .insert(folderID: nil, before: "w"), gapIndex: 5, depth: 0))
        // Empty or collapsed folders: the gap below is outside.
        XCTAssertEqual(list(6, .bottom), SidebarDrop(action: .insert(folderID: nil, before: "shut"), gapIndex: 7, depth: 0))
        XCTAssertEqual(list(7, .bottom), SidebarDrop(action: .insert(folderID: nil, before: nil), gapIndex: 8, depth: 0))
        XCTAssertEqual(list(0, .bottom), SidebarDrop(action: .insert(folderID: nil, before: "a"), gapIndex: 1, depth: 0))
        XCTAssertNil(list(5, .middle), "a list never drops onto itself")
    }

    func testFoldersOnlyUseTopLevelGaps() {
        let drag = SidebarDragItem.folder("shut")
        XCTAssertEqual(list(2, .bottom, dragging: drag)?.action, .insert(folderID: nil, before: "w"))
        XCTAssertEqual(list(3, .bottom, dragging: drag), SidebarDrop(action: .insert(folderID: nil, before: "home"), gapIndex: 2, depth: 0))
        XCTAssertEqual(list(4, .bottom, indented: true, dragging: drag), SidebarDrop(action: .insert(folderID: nil, before: "w"), gapIndex: 5, depth: 0))
        XCTAssertEqual(list(6, .middle, dragging: drag)?.action, .insert(folderID: nil, before: "shut"))
        XCTAssertNil(list(3, .top, dragging: .folder("home")), "a folder never drops among its own lists")
    }

    // u1, u2(done), [Dairy: d1], [Produce: empty], [Shut: collapsed], Other Lists heading, list "work"
    private let tasks: [TaskDropRow] = [
        TaskDropRow(id: "u1", kind: .item(sectionID: nil, isCompleted: false)),
        TaskDropRow(id: "u2", kind: .item(sectionID: nil, isCompleted: true)),
        TaskDropRow(id: "dairy", kind: .section(isCollapsed: false)),
        TaskDropRow(id: "d1", kind: .item(sectionID: "dairy", isCompleted: false)),
        TaskDropRow(id: "produce", kind: .section(isCollapsed: false)),
        TaskDropRow(id: "shut", kind: .section(isCollapsed: true)),
        TaskDropRow(id: "other", kind: .inert),
        TaskDropRow(id: "work", kind: .otherList),
    ]

    private func task(_ index: Int, _ zone: DropZone, id: String = "x", completed: Bool = false) -> TaskDrop? {
        TaskDropResolver.resolve(rows: tasks, draggingID: id, draggingCompleted: completed, over: index, zone: zone)
    }

    func testTaskNamesHighlightSectionsAndLists() {
        XCTAssertEqual(task(2, .middle)?.action, .appendToSection("dairy"))
        XCTAssertEqual(task(5, .bottom)?.action, .appendToSection("shut"), "collapsed sections take drops on the name")
        XCTAssertEqual(task(7, .top)?.action, .appendToList("work"))
        XCTAssertNil(task(6, .middle), "headings such as folders are not destinations")
    }

    func testTaskGapsInsideAndOutsideSections() {
        XCTAssertEqual(task(3, .top), TaskDrop(action: .insert(sectionID: "dairy", before: "d1"), gapIndex: 3, depth: 1))
        XCTAssertEqual(task(3, .bottom), TaskDrop(action: .insert(sectionID: "dairy", before: nil), gapIndex: 4, depth: 1))
        // Above the first section: out of any section, at the end of the open unsectioned tasks.
        XCTAssertEqual(task(2, .top), TaskDrop(action: .insert(sectionID: nil, before: nil), gapIndex: 1, depth: 0))
        XCTAssertEqual(task(0, .top), TaskDrop(action: .insert(sectionID: nil, before: "u1"), gapIndex: 0, depth: 0))
        // Empty section: the gap sits right under its heading.
        XCTAssertEqual(task(4, .bottom), TaskDrop(action: .insert(sectionID: "produce", before: nil), gapIndex: 5, depth: 1))
        // Above a collapsed section's neighbour: the collapsed one is highlighted instead of a hidden gap.
        XCTAssertEqual(task(6, .top), nil)
        XCTAssertEqual(task(5, .top), TaskDrop(action: .insert(sectionID: "produce", before: nil), gapIndex: 5, depth: 1))
    }

    func testDoneTasksStayAfterOpenTasks() {
        XCTAssertEqual(task(1, .bottom), TaskDrop(action: .insert(sectionID: nil, before: nil), gapIndex: 1, depth: 0))
        XCTAssertEqual(task(0, .top, completed: true), TaskDrop(action: .insert(sectionID: nil, before: "u2"), gapIndex: 1, depth: 0))
        XCTAssertEqual(task(3, .top, completed: true), TaskDrop(action: .insert(sectionID: "dairy", before: nil), gapIndex: 4, depth: 1))
        XCTAssertNil(task(0, .top, id: "u1"))
    }

    func testLeftEdgeOfSectionBoundaryMovesToRealUnsectionedPosition() {
        let drop = TaskDropResolver.resolve(
            rows: tasks, draggingID: "other-task", draggingCompleted: false,
            over: 3, zone: .bottom, indented: false
        )
        XCTAssertEqual(drop, TaskDrop(action: .insert(sectionID: nil, before: nil), gapIndex: 1, depth: 0))
        XCTAssertEqual(task(3, .bottom)?.action, .insert(sectionID: "dairy", before: nil))
    }

    func testEmptyUnsectionedQueueDoesNotCountHeadingsAsTasks() {
        let rows = Array(tasks.dropFirst(2))
        let drop = TaskDropResolver.resolve(
            rows: rows, draggingID: "d1", draggingCompleted: true, over: 0, zone: .top
        )
        XCTAssertEqual(drop, TaskDrop(action: .insert(sectionID: nil, before: nil), gapIndex: 0, depth: 0))
    }
}
