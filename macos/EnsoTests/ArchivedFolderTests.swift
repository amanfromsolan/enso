import Foundation
import Testing
@testable import Enso

@MainActor
struct ArchivedFolderTests {
    private let inner = TerminalSession(title: "inner", workingDirectory: "/tmp/p/sub")
    private let tab = TerminalSession(title: "main", workingDirectory: "/tmp/p")
    private let loose = TerminalSession(title: "loose", workingDirectory: "/tmp")

    private func makeStore() -> (TerminalSessionStore, TerminalFolder) {
        let sub = TerminalFolder(title: "Sub", sessions: [inner])
        let folder = TerminalFolder(title: "Project", items: [.tab(tab), .folder(sub)])
        let other = TerminalFolder(title: "Other", sessions: [])
        let store = TerminalSessionStore(
            spaces: [SidebarSpace(name: "Main", pinnedFolders: [other, folder], tabs: [loose])],
            persistToDisk: false
        )
        return (store, folder)
    }

    @Test func archiveHidesEverythingAndSelectsFirstRemainingTab() {
        let (store, folder) = makeStore()
        store.selection = inner.id
        store.archiveFolder(folder.id)

        #expect(store.sessions.map(\.id) == [loose.id])
        #expect(store.selection == loose.id)
        #expect(store.recencyOrderedSessionsAcrossSpaces().map(\.session.id) == [loose.id])
        #expect(store.switcherOrderedSessions(inSpace: store.activeSpaceID).map(\.id) == [loose.id])
        #expect(!store.reveal(tab.id))
        #expect(store.activeSpace.archivedFolders.map(\.id) == [folder.id])
        #expect(!store.activeSpace.archivedSessions.contains { !$0.isSleeping })
        // The launch cleanup must still know these tabs.
        #expect(Set(store.knownSessions.map(\.id)) == [tab.id, inner.id, loose.id])
        #expect(store.activeSpace.archivedFolders[0].lastWorkingDirectory != nil)
    }

    @Test func archivingTheLastTabsLeavesNothingSelected() {
        let (store, folder) = makeStore()
        store.close(sessionID: loose.id)
        store.selection = tab.id
        store.archiveFolder(folder.id)
        #expect(store.selection == nil)
        #expect(store.multiSelection.isEmpty)
    }

    @Test func restoreIsFirstOpenAsleepAndKeepsSelection() {
        let (store, folder) = makeStore()
        store.selection = loose.id
        store.collapsedFolderIDs = [folder.id]
        store.archiveFolder(folder.id)
        store.sidebarViewMode = .active
        store.restoreFolder(folder.id)

        let restored = store.activeSpace.pinnedFolders.first
        #expect(restored?.id == folder.id)
        #expect(restored?.allSessions.map(\.id) == [tab.id, inner.id])
        #expect(restored?.subfolders.map(\.title) == ["Sub"])
        #expect(restored?.allSessions.map(\.isSleeping) == [true, true])
        #expect(store.selection == loose.id)
        #expect(store.collapsedFolderIDs.isEmpty)
        #expect(store.sidebarViewMode == .folders)
        #expect(store.activeSpace.archivedFolders.isEmpty)
    }

    @Test func splitComesBackWithItsFolder() {
        let (store, folder) = makeStore()
        store.selection = tab.id
        store.splitSelection(direction: .horizontal)
        let members = store.splitContainers.first.map { Set($0.memberIDs) }
        store.archiveFolder(folder.id)
        store.restoreFolder(folder.id)
        #expect(store.splitContainers.first.map { Set($0.memberIDs) } == members)
    }

    @Test func archiveSurvivesTheStateFileAndStampsIt() throws {
        let (store, folder) = makeStore()
        #expect(TerminalSessionStore.schemaVersion(for: store.spaces) == 1)
        store.archiveFolder(folder.id)
        let version = TerminalSessionStore.schemaVersion(for: store.spaces)
        // 0.12.0-next.6 understands 1, and opens this read-only.
        #expect(version == 2)
        let data = try JSONEncoder().encode(TerminalSessionStore.PersistedState(version: version, spaces: store.spaces))
        let state = try #require(TerminalSessionStore.decodeState(from: data))
        #expect(!state.isFutureSchema)
        #expect(state.spaces == store.spaces)
    }

    @Test func olderFilesHaveNoArchive() throws {
        let data = try JSONEncoder().encode(SidebarSpace(name: "Old", tabs: [loose]))
        #expect(!String(decoding: data, as: UTF8.self).contains("archivedFolders"))
        #expect(try JSONDecoder().decode(SidebarSpace.self, from: data).archivedFolders.isEmpty)
    }

    @Test func newFolderIsFirstAndAsksForItsName() {
        let (store, _) = makeStore()
        store.selection = loose.id
        let id = store.createFolder()
        #expect(store.activeSpace.pinnedItems.first?.id == id)
        #expect(store.activeSpace.pinnedFolders.first?.title == "New Folder")
        #expect(store.renameRequest == .folder(id))
        store.renameRequest = nil
        store.createFolder(title: "  zebra ")
        #expect(store.activeSpace.pinnedFolders.first?.title == "zebra")
        #expect(store.renameRequest == nil)
        #expect(store.selection == loose.id)
    }

    @Test func finderFolderIsMatchedByPathThenMade() {
        let (store, folder) = makeStore()
        store.selection = loose.id
        store.archiveFolder(folder.id)
        let known = store.activeSpace.archivedFolders[0].lastWorkingDirectory ?? ""
        store.openFolder(forDirectory: known + "/")
        #expect(store.activeSpace.archivedFolders.isEmpty)
        #expect(store.activeSpace.pinnedFolders.first?.id == folder.id)

        store.openFolder(forDirectory: "/usr/share")
        let made = store.activeSpace.pinnedFolders.first
        #expect(made?.title == "share")
        #expect(made?.lastWorkingDirectory == "/usr/share")
        #expect(made?.sessions.map(\.workingDirectory) == ["/usr/share"])
        #expect(store.selection == made?.sessions.first?.id)
        let count = store.activeSpace.pinnedFolders.count
        store.openFolder(forDirectory: "/usr/share")
        #expect(store.activeSpace.pinnedFolders.count == count)
    }

    @Test func newTerminalIsLooseWhateverFolderYoureIn() {
        let (store, _) = makeStore()
        store.selection = tab.id
        store.createLooseSession()
        #expect(store.activeSpace.pinnedItems.last?.id == store.selection)
        #expect(store.selectedSession?.workingDirectory == "/tmp/p")
    }

    @Test func searchRanksNamesOverPaths() {
        func folder(_ title: String, _ path: String?) -> TerminalFolder {
            TerminalFolder(title: title, items: [], lastWorkingDirectory: path)
        }
        let all = [
            folder("Misc", "/Users/sam/dev/my-app"),
            folder("Big App", nil),
            folder("App Store", "/Users/sam/dev/projects/store"),
            folder("app", "/tmp"),
        ]
        func find(_ query: String) -> [ArchivedFolderSearch.Match] {
            ArchivedFolderSearch.matches(query, in: all, home: "/Users/sam")
        }
        #expect(find(" APP ").map(\.folder.title) == ["app", "App Store", "Big App", "Misc"])
        #expect(find("app").map(\.path) == ["/tmp", "projects/store", nil, "~/dev/my-app"])
        #expect(find("").map(\.folder.title) == all.map(\.title))
        #expect(find("sam").isEmpty)
        #expect(find("/users/sam").count == 2)
        #expect(find("store dev").map(\.path) == ["~/dev/projects/store"])
    }

    @Test func footLayoutMatchesTheDesign() {
        #expect(SidebarFootLayout(sidebarWidth: 236, count: 3).rowWidth == 90)
        let narrow = SidebarFootLayout(sidebarWidth: 200, count: 8)
        #expect(narrow.cell == 24 && narrow.isPlusLifted && narrow.overflows)
        let five = SidebarFootLayout(sidebarWidth: 200, count: 5)
        #expect(five.cell == 24 && !five.isPlusLifted && !five.overflows)
    }

    /// The colours the design resolved for a green, Medium space.
    @Test func folderInkMatchesTheDesign() {
        let tone = SpaceChromeTone(colour: SpaceColour(hue: .green, strength: 2))
        let dark = Tone.folder.toned(in: tone.dark, dark: true)
        let light = Tone.folder.toned(in: tone.light, dark: false)
        for (got, want) in [(dark, (174.0, 193.0, 176.0)), (light, (81.0, 106.0, 87.0))] {
            #expect(abs(got.r - want.0) < 1 && abs(got.g - want.1) < 1 && abs(got.b - want.2) < 1)
        }
    }
}
