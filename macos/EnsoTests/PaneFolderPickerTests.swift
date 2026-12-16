import Foundation
import Testing
@testable import Enso

/// The pane header's folder menu: what it lists, what it counts, and where
/// picking a folder lands.
@MainActor
struct PaneFolderPickerTests {
    private func tab(_ title: String) -> TerminalSession {
        TerminalSession(title: title, workingDirectory: NSHomeDirectory())
    }

    @Test func listsFoldersDepthFirstWithoutLooseTabs() {
        let nested = TerminalFolder(title: "Nested", sessions: [tab("inner")])
        var parent = TerminalFolder(title: "Parent", sessions: [tab("outer")])
        parent.items.append(.folder(nested))
        let space = SidebarSpace(
            name: "Main", pinnedItems: [.tab(tab("pinned")), .folder(parent)], ephemeralSessions: [tab("loose")]
        )

        #expect(space.folderMenuRows.map(\.folder.title) == ["Parent", "Nested"])
        #expect(space.folderMenuRows.map(\.depth) == [0, 1])
    }

    @Test func splitCountsAsOneTab() throws {
        let folder = TerminalFolder(title: "Work", sessions: [tab("a"), tab("b")])
        let store = TerminalSessionStore(
            spaces: [SidebarSpace(name: "Main", pinnedItems: [.folder(folder)], lastSelection: folder.sessions[0].id)],
            persistToDisk: false
        )
        store.splitSelection(direction: .horizontal)

        let work = try #require(store.activeSpace.pinnedFolders.first)
        #expect(work.sessions.count == 3)
        #expect(store.tabCount(in: work) == 2)
    }

    @Test func openingAFolderReturnsToItsLastUsedTab() throws {
        let (first, second, elsewhere) = (tab("first"), tab("second"), tab("elsewhere"))
        let folder = TerminalFolder(title: "Work", sessions: [first, second])
        let store = TerminalSessionStore(
            spaces: [SidebarSpace(name: "Main", pinnedItems: [.folder(folder)], ephemeralSessions: [elsewhere])],
            persistToDisk: false
        )
        store.selection = second.id
        store.selection = elsewhere.id

        let work = try #require(store.activeSpace.pinnedFolders.first)
        store.open(work, inSpace: store.activeSpaceID)
        #expect(store.selection == second.id)
    }

    @Test func openingAnEmptyFolderStartsATabInIt() throws {
        let folder = TerminalFolder(title: "Empty", sessions: [])
        let store = TerminalSessionStore(
            spaces: [SidebarSpace(name: "Main", pinnedItems: [.folder(folder)], ephemeralSessions: [tab("a")])],
            persistToDisk: false
        )
        let empty = try #require(store.activeSpace.pinnedFolders.first)
        store.open(empty, inSpace: store.activeSpaceID)

        let selection = try #require(store.selection)
        #expect(store.activeSpace.folder(containing: selection)?.id == folder.id)
    }
}
