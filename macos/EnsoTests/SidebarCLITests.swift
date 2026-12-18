import Foundation
import Testing
@testable import Enso

@MainActor
struct SidebarCLITests {
    private func makeCLI(_ spaces: [SidebarSpace], readOnly: Bool = false) -> SidebarCLI {
        let store = TerminalSessionStore(spaces: spaces, persistToDisk: false, stateIsReadOnly: readOnly)
        return SidebarCLI(store: store, events: EnsoServerEvents(store: store))
    }

    @Test func importsOnceAndKeepsUserPlacementOverReconnectAndNameReuse() throws {
        let local = TerminalSession(title: "Parent", workingDirectory: "/")
        let cli = makeCLI([SidebarSpace(name: "Work", tabs: [local]), SidebarSpace(name: "Other")])
        let parent = ["address": "t1", "name": local.serverTarget, "state": "live"]
        let child: [String: Any] = [
            "address": "t2", "name": "worker", "state": "live", "parent": "t1", "pid": 123,
            "argv": ["claude"], "foreground": ["pid": 123, "name": "claude", "cwd": "/project"]
        ]
        let anonymous = ["address": "t3", "state": "live", "cwd": "/tmp"]
        cli.store.activateSpace(cli.store.spaces[1].id)
        cli.events.handle(["terminals": [parent, child, anonymous]])
        let job = try #require(cli.store.spaces[0].sessions.last)
        #expect(job.runningProcess == .claude)
        #expect(job.workingDirectory == "/project")
        #expect(job.serverTarget == "t2")
        #expect(cli.store.activeSpace.sessions.map(\.serverTarget) == ["t3"])
        #expect(cli.store.selection == nil)
        _ = try cli.execute(["pin", "worker"], cwd: "/")
        _ = try cli.execute(["rename", "t2", "Review"], cwd: "/")
        let saved = try JSONEncoder().encode(cli.store.spaces)
        let restored = makeCLI(try JSONDecoder().decode([SidebarSpace].self, from: saved))
        restored.events.handle(["params": ["terminals": [parent, child, anonymous]]])
        restored.events.handle(["params": ["type": "created", "terminal": "t2", "data": child]])
        #expect(restored.store.sessions.count == 3)
        #expect(restored.store.spaces[0].pinnedSessions.last?.title == "Review")
        #expect(restored.store.spaces[0].pinnedSessions.last?.id == job.id)
        restored.events.handle(["terminals": [parent, anonymous, ["address": "t2", "state": "finished"],
                                               ["address": "t4", "state": "live", "name": "worker"]]])
        #expect(restored.store.sessions.map(\.serverTarget) == [local.serverTarget, "t4", "t3"])
        restored.events.handle(["params": ["type": "finished", "terminal": "t4", "data": ["reason": "exited"]]])
        #expect(restored.store.sessions.map(\.serverTarget) == [local.serverTarget, "t3"])
    }

    @Test func moveBetweenSpacesRepairsSelectionAndPreservesNestedOrder() throws {
        let a = TerminalSession(title: "A", workingDirectory: "/")
        let b = TerminalSession(title: "B", workingDirectory: "/")
        let cli = makeCLI([SidebarSpace(name: "One", tabs: [a, b], lastSelection: a.id)])
        cli.store.multiSelection = [a.id, b.id]
        for args in [
            ["create", "space", "Two"], ["create", "folder", "Two", "Services"],
            ["create", "folder", "Two", "Local", "--folder", "Services"],
            ["create", "tab", "Two", "Web", "--folder", "Local"],
            ["move", "A", "--space", "Two", "--folder", "Local"],
            ["move", "A", "--before", "Web"]
        ] {
            _ = try cli.execute(args, cwd: "/project")
        }
        #expect(cli.store.activeSpace.name == "One")
        #expect(cli.store.selection == b.id)
        #expect(cli.store.multiSelection == [b.id])
        let folder = try #require(cli.store.spaces.last?.allFolders.last)
        #expect(folder.sessions.map(\.title) == ["A", "Web"])
        #expect(folder.sessions.last?.workingDirectory == "/project")
        cli.store.toggleFolderExpansion(folder.id)
        let rows = try #require(cli.execute(["sidebar"], cwd: "/")["rows"] as? [[String: Any]])
        #expect(rows.compactMap { $0["name"] as? String } == ["One", "B", "Two", "Services", "Local", "A", "Web"])
        #expect(rows.last?["folder"] as? String == folder.id.uuidString)
        // Still accepted, and changes nothing: there is one list.
        _ = try cli.execute(["unpin", "A"], cwd: "/")
        #expect(folder.sessions.first?.id == a.id)
        #expect(cli.store.spaces.last?.allFolders.last?.sessions.map(\.title) == ["A", "Web"])
        _ = try cli.execute(["close", "Web"], cwd: "/")
        #expect(cli.store.spaces.last?.sessions.map(\.id) == [a.id])
    }

    @Test func reorderRespectsSplitBoundaries() throws {
        let a = TerminalSession(title: "A", workingDirectory: "/")
        let b = TerminalSession(title: "B", workingDirectory: "/")
        let cli = makeCLI([SidebarSpace(name: "Main", tabs: [b, a], lastSelection: a.id)])
        cli.store.splitSelection(direction: .horizontal)
        let sibling = try #require(cli.store.selection)
        _ = try cli.execute(["move", "B", "--after", "A"], cwd: "/")
        #expect(cli.store.sessions.map(\.id) == [a.id, sibling, b.id])
        _ = try cli.execute(["move", "A", "--after", sibling.uuidString], cwd: "/")
        #expect(cli.store.sessions.map(\.id) == [sibling, a.id, b.id])
        #expect(cli.store.splitContainers.count == 1)
        _ = try cli.execute(["move", "B", "--before", "A"], cwd: "/")
        #expect(cli.store.sessions.map(\.id) == [b.id, sibling, a.id])
    }

    @Test func movingAFolderKeepsItsSubtreeAndRejectsCycles() throws {
        let a = TerminalSession(title: "A", workingDirectory: "/")
        let inner = TerminalFolder(title: "Inner", sessions: [a])
        let outer = TerminalFolder(title: "Outer", items: [.folder(inner)])
        let cli = makeCLI([SidebarSpace(name: "One", pinnedFolders: [outer]), SidebarSpace(name: "Two")])
        #expect(throws: SidebarCLI.Failure.self) {
            try cli.execute(["move", "folder", "Outer", "--folder", "Inner"], cwd: "/")
        }
        _ = try cli.execute(["move", "folder", "Outer", "--space", "Two"], cwd: "/")
        _ = try cli.execute(["move", "space", "Two", "--before", "One"], cwd: "/")
        #expect(cli.store.activeSpace.name == "One")
        #expect(cli.store.selection == nil)
        #expect(cli.store.spaces.first?.folder(containing: a.id)?.id == inner.id)
        #expect(cli.store.spaces.first?.pinnedFolders.first?.id == outer.id)
    }

    @Test func refusesAmbiguityAndInvalidMovesBeforeMutating() throws {
        let a = TerminalSession(title: "same", workingDirectory: "/")
        let b = TerminalSession(title: "same", workingDirectory: "/")
        let space = SidebarSpace(name: "Main", tabs: [a, b])
        let cli = makeCLI([space])
        let before = cli.store.spaces
        for args in [["close", "same"], ["move", a.id.uuidString, "--space", "missing"],
                     ["move", b.id.uuidString, "--folder", "missing"], ["pin", "t1"],
                     ["create", "tab", "Main", "Bad", "--unknown"]] {
            #expect(throws: SidebarCLI.Failure.self) { try cli.execute(args, cwd: "/") }
        }
        #expect(cli.store.spaces == before)
        let readOnly = makeCLI([space], readOnly: true)
        #expect(throws: SidebarCLI.Failure.self) { try readOnly.execute(["close", a.id.uuidString], cwd: "/") }
    }

    @Test func sleepDoesNotReimportOrCloseTheTabAndWakeGetsAFreshShell() throws {
        let cli = makeCLI([SidebarSpace(name: "Main")])
        let job = ["address": "t5", "state": "live", "name": "build"]
        cli.events.handle(["terminals": [job]])
        let id = try #require(cli.store.sessions.first?.id)
        _ = try cli.execute(["sleep", "t5"], cwd: "/")
        cli.events.handle(["terminals": [job]])
        cli.events.handle(["params": ["type": "finished", "terminal": "t5", "data": ["reason": "killed"]]])
        #expect(cli.store.sessions.count == 1)
        #expect(cli.store.sessions.first?.isSleeping == true)
        _ = try cli.execute(["wake", id.uuidString], cwd: "/")
        #expect(cli.store.sessions.first?.serverTarget == EnsoServer.terminalName(for: id))
    }
}
