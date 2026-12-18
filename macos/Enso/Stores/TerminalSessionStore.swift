import AppKit
import Combine
import Foundation

@MainActor
final class TerminalSessionStore: ObservableObject {
    /// Swipeable sidebar spaces; always at least one.
    @Published private(set) var spaces: [SidebarSpace] {
        didSet { refreshTone() }
    }
    @Published private(set) var activeSpaceID: SidebarSpace.ID {
        didSet { refreshTone() }
    }

    /// The chrome's tone (the active space's colour), animated. See
    /// SpaceTone.swift.
    let toneDriver = SpaceToneDriver()

    /// The colour picker's live value while it drags: rendered instead of
    /// the space's saved colour, instantly (or springing, when the preview is
    /// `animated`: the picker's snap on release), and never saved. Ignored
    /// unless it names the active space. Clear it (or call
    /// `commitSpaceColour`) when the picker goes away. See SpaceTone.swift
    /// for the whole flow.
    ///
    /// Deliberately NOT @Published: it's written every frame of a pad drag,
    /// and a publish here fires this store's objectWillChange, re-running
    /// every view that observes the store (the root, the sidebar and each
    /// space page, the footer and top bar, the workspace and its terminal
    /// representables, the menu commands) 60–120 times a second. Nothing
    /// draws from it directly: the chrome reads the tone through
    /// `toneDriver`, which `refreshTone()` re-aims.
    var previewColour: SpaceColourPreview? {
        didSet { refreshTone() }
    }

    /// The space a Delete Space gesture is asking about. While it's set the
    /// root shows the confirmation popover (TerminalRootView); confirming
    /// deletes, anything else clears it. Set through
    /// `CloseConfirmation.deleteSpace`, never deleted from here.
    @Published var pendingSpaceDeletion: SidebarSpace.ID?

    /// What the chrome was last told to show, to tell a space switch
    /// (crossfade) from a colour change (spring) from a drag (instant).
    private var toneKey: ToneKey?

    private struct ToneKey: Equatable {
        var spaceID: SidebarSpace.ID
        var colour: SpaceColour
        var preview: SpaceColourPreview?
    }

    @Published var selection: TerminalSession.ID? {
        didSet {
            touch(selection)
            recordRecency(selection)
            clearAttention(selection)
            wakeIfSleeping(selection)
        }
    }

    /// While set, a selection assignment skips only the wake side effect;
    /// touch, recency, and attention behave like any assignment. Shaped
    /// like isCyclingSelection, but scoped to one setSelection call.
    private var suppressWakeOnSelection = false

    /// THE programmatic selection assignment. Only genuine user picks may
    /// wake a sleeping tab — a row tap, the switcher's committed pick, a
    /// palette row, the sleeping card's wake — so every transition that
    /// lands on a tab the user didn't aim at (space switches, close
    /// fallbacks, scene restoration, the switcher's Esc) passes
    /// `waking: false` and, at worst, parks the workspace on the sleeping
    /// card instead of spawning a shell unasked.
    func setSelection(_ sessionID: TerminalSession.ID?, waking: Bool) {
        guard !waking else {
            selection = sessionID
            return
        }
        suppressWakeOnSelection = true
        selection = sessionID
        suppressWakeOnSelection = false
    }
    /// Rows highlighted for multi-select actions (folder creation, bulk close).
    @Published var multiSelection: Set<TerminalSession.ID> = []

    /// Split containers: each groups the tabs participating in one split
    /// layout (every pane is a real tab; the container only records the
    /// grouping and geometry). Persisted with the sidebar structure so a
    /// split survives relaunch.
    @Published private(set) var splitContainers: [SplitContainer] = []

    /// Most-recently-used selection order per space; drives the Ctrl-Tab
    /// switcher. Session-only — falls back to display order on launch.
    private var recency: [SidebarSpace.ID: [TerminalSession.ID]] = [:]
    /// While the Ctrl-Tab switcher previews tabs, selection changes must not
    /// reshuffle recency; the switcher records its final pick on commit.
    var isCyclingSelection = false

    /// Folders the user collapsed; shared by the docked sidebar and the
    /// edge-peek panel so state survives sidebar hiding, and persisted in
    /// state.json so a relaunch reopens the tree the way it was left.
    /// Inverted (collapsed, not expanded) so new folders start open.
    @Published var collapsedFolderIDs: Set<TerminalFolder.ID> = []

    /// Sidebar visibility (⌘B / titlebar button); remembered across launches.
    @Published var isSidebarVisible: Bool = UserDefaults.standard.object(forKey: "sidebarVisible") as? Bool ?? true {
        didSet { UserDefaults.standard.set(isSidebarVisible, forKey: "sidebarVisible") }
    }

    /// What the sidebar's list shows: the folder tree, or the flat list of
    /// what's active. Switched by the name line's filter; remembered across
    /// launches.
    @Published var sidebarViewMode: SidebarViewMode =
        UserDefaults.standard.string(forKey: "sidebarViewMode").flatMap(SidebarViewMode.init) ?? .folders {
        didSet { UserDefaults.standard.set(sidebarViewMode.rawValue, forKey: "sidebarViewMode") }
    }

    /// The one source of truth for the sidebar's width — every layout that
    /// once hardcoded 248 now follows this. The trailing-edge drag handle
    /// writes it live; the setter hard-clamps so no caller can push it out
    /// of range, and it survives launches.
    static let defaultSidebarWidth: CGFloat = 248
    static let minSidebarWidth: CGFloat = 200
    static let maxSidebarWidth: CGFloat = 360

    @Published private(set) var sidebarWidth: CGFloat = {
        let stored = UserDefaults.standard.object(forKey: "sidebarWidth") as? Double
        let value = stored.map { CGFloat($0) } ?? TerminalSessionStore.defaultSidebarWidth
        return min(TerminalSessionStore.maxSidebarWidth,
                   max(TerminalSessionStore.minSidebarWidth, value))
    }() {
        didSet { UserDefaults.standard.set(Double(sidebarWidth), forKey: "sidebarWidth") }
    }

    /// The one entry point for resizing (the trailing-edge drag handle),
    /// clamped so the width can never leave [min, max] no matter the caller.
    func setSidebarWidth(_ width: CGFloat) {
        sidebarWidth = min(Self.maxSidebarWidth, max(Self.minSidebarWidth, width))
    }

    private let persistToDisk: Bool

    /// Set when the state file on disk was written by a build with a newer
    /// schema than this one understands. Gates `save()` AND every
    /// destructive piece of housekeeping that keys off "the tabs I know
    /// about" — because when the file didn't decode, the tabs we know
    /// about are one fresh default tab and everything else looks like an
    /// orphan. See the load path and `isStateReadOnly`.
    private var stateFileIsReadOnly = false

    /// Whether this launch is running off a state file it must not write —
    /// and, just as importantly, must not garbage-collect against. Our view
    /// of which tabs exist is untrustworthy here, so the agent-session
    /// layer's orphan GC, the close-time record drop, and the ephemeral
    /// expiry sweep all stand down: a downgrade must cost the user a
    /// session's worth of persistence, never their conversations.
    var isStateReadOnly: Bool { stateFileIsReadOnly }

    /// Wake-setting changes take effect live: a raised count or a switch to
    /// "wake everything" starts a fresh sweep instead of waiting for the
    /// next space switch. UserDefaults.didChangeNotification fires on every
    /// defaults write (sidebar width, tab naming…), so the observer keeps a
    /// snapshot and only re-sweeps on an actual wake-setting change.
    private var wakeSettingsObserver: NSObjectProtocol?
    private var lastWakeSettings: (policy: String?, count: Int?) = (nil, nil)

    private static func wakeSettingsSnapshot() -> (policy: String?, count: Int?) {
        let defaults = UserDefaults.standard
        return (
            defaults.string(forKey: agentWakePolicyDefaultsKey),
            defaults.object(forKey: agentWakeRecentCountDefaultsKey) as? Int
        )
    }

    /// `stateIsReadOnly` is only ever passed alongside explicit `spaces`:
    /// the real launch decides it from the file it loaded (below), and a
    /// store handed its spaces directly has no file to judge — so tests
    /// covering the stand-down behavior say so up front.
    init(
        spaces: [SidebarSpace]? = nil,
        persistToDisk: Bool = true,
        stateIsReadOnly: Bool = false
    ) {
        self.persistToDisk = persistToDisk
        self.stateFileIsReadOnly = stateIsReadOnly

        var loaded: [SidebarSpace]
        var loadedContainers: [SplitContainer] = []
        var loadedCollapsed: Set<TerminalFolder.ID> = []
        if let spaces {
            loaded = spaces
        } else if persistToDisk, let state = Self.loadState() {
            loaded = state.spaces
            loadedContainers = state.splitContainers ?? []
            loadedCollapsed = Set(state.collapsedFolderIDs ?? [])
            // A file from a newer build carries fields this one would drop
            // on re-encode, so the safe move is to read what we understand
            // and never write back: the user keeps their spaces for the
            // session, and running an older Enso can't truncate — or, if
            // the body didn't decode at all, erase — what the newer one
            // saved. The next launch of the newer build finds it intact.
            if state.isFutureSchema {
                stateFileIsReadOnly = true
                NSLog(
                    "Enso: state.json is schema v%d, this build understands v%d — loading read-only.",
                    state.schemaVersion, Self.stateSchemaVersion
                )
            }
        } else {
            loaded = []
        }

        if loaded.isEmpty {
            loaded = [SidebarSpace(name: "Main", tabs: [Self.makeSession()])]
        }

        self.spaces = loaded
        self.activeSpaceID = loaded[0].id
        self.splitContainers = loadedContainers
        // Deleted folders would otherwise haunt the set as dead UUIDs.
        self.collapsedFolderIDs = loadedCollapsed
            .intersection(loaded.flatMap { space in
                (space.allFolders + space.archivedFolders.flatMap { [$0] + $0.items.allFolders }).map(\.id)
            })
        // A stale state file may reference tabs that no longer exist;
        // membership must only ever cover live sessions.
        pruneSplitContainerMembership()

        landOnPopulatedSpace()

        refreshTone()

        if persistToDisk {
            lastWakeSettings = Self.wakeSettingsSnapshot()
            wakeSettingsObserver = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    let snapshot = Self.wakeSettingsSnapshot()
                    guard snapshot != self.lastWakeSettings else { return }
                    self.lastWakeSettings = snapshot
                    self.eagerlyRestoreAgentSessions()
                }
            }
        }
    }

    /// Lands the launch on a space that actually has tabs and restores its
    /// remembered selection. Non-waking on purpose: launch restores the
    /// exact shape the app quit in, and a selection that was asleep then
    /// comes back asleep, showing its sleeping card.
    private func landOnPopulatedSpace() {
        if activeSpace.sessions.isEmpty, let first = spaces.first(where: { !$0.sessions.isEmpty }) {
            activeSpaceID = first.id
        }
        setSelection(activeSpace.lastSelection ?? activeSpace.sessions.first?.id, waking: false)
    }

    // MARK: - Spaces

    var activeSpace: SidebarSpace {
        spaces.first { $0.id == activeSpaceID } ?? spaces[0]
    }

    /// THE space-transition path — every caller that changes activeSpaceID
    /// (space switch, cross-space tab creation, reveal, delete-space
    /// fallback) goes through here, because the transition's invariants
    /// only hold when applied as one unit: space and FINAL selection land
    /// together, the state is saved once, and the eager sweep is scheduled
    /// last. The sweep ranks and excludes against `selection`, so a caller
    /// that switched first and selected afterwards would aim it at a
    /// selection about to change — spending a warm slot on the tab the
    /// user is about to open anyway, and excluding the wrong one.
    ///
    /// `selecting:` nil means "the space's remembered selection", validated
    /// against its live sessions and falling back to the first tab.
    /// Activating the already-active space just lands the selection: no
    /// transition happened, so the sweep isn't re-aimed.
    func activateSpace(_ spaceID: SidebarSpace.ID, selecting sessionID: TerminalSession.ID? = nil) {
        guard spaces.contains(where: { $0.id == spaceID }) else { return }
        if spaceID == activeSpaceID {
            guard let sessionID else { return }
            // Non-waking: callers passing an explicit id (reveal, tab
            // creation) decide themselves whether the landing is a pick
            // that wakes.
            setSelection(sessionID, waking: false)
            multiSelection = [sessionID]
            save()
            return
        }
        // The departing space remembers its selection for the next visit.
        // After deleteSpace the departing space is already gone and this is
        // a harmless no-op.
        withSpace(activeSpaceID) { $0.lastSelection = selection }
        activeSpaceID = spaceID
        setSelection(sessionID ?? landingSelection(in: activeSpace), waking: false)
        multiSelection = selection.map { [$0] } ?? []
        save()
        // Warm-up follows the user: drop the old space's unfired restore
        // ticks and sweep the space now in front of them.
        scheduleEagerRestoreSweep()
    }

    /// The space's landing selection when a transition names none: the
    /// remembered one while it is still present AND awake. A sleeping
    /// remembered tab is skipped for the first awake row — the user picked
    /// a space, not that tab, and parking them on a sleeping card they
    /// never chose reads wrong — unless the whole space is asleep, where
    /// the remembered card is the most honest thing to show.
    private func landingSelection(in space: SidebarSpace) -> TerminalSession.ID? {
        let sessions = space.sessions
        if let remembered = space.lastSelection.flatMap({ last in sessions.first { $0.id == last } }) {
            if !remembered.isSleeping || sessions.allSatisfy({ $0.isSleeping }) {
                return remembered.id
            }
        }
        return (sessions.first { !$0.isSleeping } ?? sessions.first)?.id
    }

    @discardableResult
    func createSpace(name: String, icon: SidebarSpace.Icon, colour: SpaceColour = .none) -> SidebarSpace.ID {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var space = SidebarSpace(
            name: trimmed.isEmpty ? "Space \(spaces.count + 1)" : trimmed,
            icon: icon,
            tabs: [Self.makeSession()]
        )
        space.colour = colour
        spaces.append(space)
        activateSpace(space.id)
        return space.id
    }

    func renameSpace(_ spaceID: SidebarSpace.ID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        withSpace(spaceID) { $0.name = trimmed }
        save()
    }

    func updateSpace(_ spaceID: SidebarSpace.ID, name: String, icon: SidebarSpace.Icon) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        withSpace(spaceID) { space in
            if !trimmed.isEmpty {
                space.name = trimmed
            }
            space.icon = icon
        }
        save()
    }

    /// Sets a space's saved colour (strength 0 = none). The chrome springs
    /// to it; a preview for the same space is cleared, so this is also how
    /// the picker commits.
    func setSpaceColour(_ spaceID: SidebarSpace.ID, to colour: SpaceColour) {
        withSpace(spaceID) { $0.colour = colour }
        if previewColour?.spaceID == spaceID {
            previewColour = nil
        }
        save()
    }

    /// The picker's release: save the snapped colour and drop the preview in
    /// one go, so the chrome springs from the dragged value to the saved one.
    func commitSpaceColour(_ spaceID: SidebarSpace.ID, _ colour: SpaceColour) {
        setSpaceColour(spaceID, to: colour)
    }

    /// Re-aims the tone driver when the active space, its colour or the
    /// preview changes; a no-op otherwise (it runs on every `spaces` write).
    private func refreshTone() {
        guard !spaces.isEmpty else { return }
        let space = activeSpace
        let preview = previewColour.flatMap { $0.spaceID == space.id ? $0 : nil }
        let key = ToneKey(spaceID: space.id, colour: space.colour, preview: preview)
        guard key != toneKey else { return }
        let previous = toneKey
        toneKey = key
        let tone = preview.map { SpaceChromeTone(hue: $0.hue, strength: $0.strength) }
            ?? SpaceChromeTone(colour: space.colour)
        let transition: SpaceToneDriver.Transition
        if let previous, previous.spaceID != key.spaceID {
            transition = .crossfade
        } else if previous == nil || (preview.map { !$0.animated } ?? false) {
            transition = .instant
        } else {
            transition = .spring
        }
        toneDriver.show(tone, transition: transition)
    }

    /// Reorders a space to the given insertion index in the current array
    /// (clamped). The active space follows by identity, so reordering never
    /// switches spaces.
    func moveSpace(_ spaceID: SidebarSpace.ID, toIndex index: Int) {
        guard let from = spaces.firstIndex(where: { $0.id == spaceID }) else { return }
        let clamped = min(max(index, 0), spaces.count)
        let to = clamped > from ? clamped - 1 : clamped
        guard to != from else { return }
        spaces.insert(spaces.remove(at: from), at: to)
        save()
    }

    /// Deletes a space and everything in it. The tabs go through the
    /// ordinary `close` path rather than a bare surface teardown, so they
    /// inherit its cleanup in full — agent records dropped, delivered
    /// attention banners pulled — instead of stranding both behind a space
    /// that no longer exists. The close CONFIRMATION belongs to the caller
    /// (the menu items ask once for the whole space); by the time this
    /// runs the user has already said yes.
    func deleteSpace(_ spaceID: SidebarSpace.ID) {
        guard spaces.count > 1, let index = spaces.firstIndex(where: { $0.id == spaceID }) else { return }
        let doomed = Set(spaces[index].sessions.map(\.id))
        let archived = Set(spaces[index].archivedSessions.map(\.id))
        if !doomed.isEmpty {
            close(sessionIDs: doomed)
        }
        // The close emptied the space but left it in place; re-find it,
        // since nothing guarantees the index survived the mutation.
        guard let index = spaces.firstIndex(where: { $0.id == spaceID }) else { return }
        spaces.remove(at: index)
        discardArchivedTabs(archived)
        // Containers whose members lived in the deleted space are gone too.
        pruneSplitContainerMembership()
        if activeSpaceID == spaceID {
            // Deleting the active space is a real transition: route it
            // through activateSpace so the fallback space gets everything a
            // switch gets — validated remembered selection, one save, and a
            // fresh eager sweep (which also cancels the deleted space's
            // unfired restore ticks, whose tabs no longer exist).
            activateSpace(spaces[min(index, spaces.count - 1)].id)
        } else {
            save()
        }
    }

    // MARK: - Derived collections

    /// Every session across all spaces (surface bookkeeping, title sync).
    var sessions: [TerminalSession] {
        spaces.flatMap(\.sessions)
    }

    /// Every tab that can still come back: the live ones and the archived.
    /// For cleanup keyed on "which tabs exist", never for listing them.
    var knownSessions: [TerminalSession] {
        sessions + spaces.flatMap(\.archivedSessions)
    }

    var selectedSession: TerminalSession? {
        guard let selection else { return nil }
        return sessions.first { $0.id == selection }
    }

    /// The folder the selected tab is filed under, if any. New tabs inherit
    /// it (#28), so "another terminal for this project" is one keystroke.
    var selectionFolder: TerminalFolder? {
        guard let selection else { return nil }
        return spaces.lazy.compactMap { $0.folder(containing: selection) }.first
    }

    // MARK: - Creation

    /// ⌘N and the sidebar's New Terminal: a loose tab at the end of the
    /// active space, whatever folder the selected tab is in, continuing in
    /// the selected tab's working directory.
    func createLooseSession() {
        createSession(workingDirectory: selectedSession?.workingDirectory)
    }

    /// ⌥⌘N: joins the active tab's folder (#28) and continues in its
    /// working directory. From a loose tab it makes another loose one.
    func createSessionInheritingWorkingDirectory() {
        if let folder = selectionFolder {
            createSession(inFolder: folder.id, workingDirectory: selectedSession?.workingDirectory)
        } else {
            createSession(workingDirectory: selectedSession?.workingDirectory)
        }
    }

    func createSession(inSpace spaceID: SidebarSpace.ID? = nil, workingDirectory: String? = nil) {
        let targetID = spaceID ?? activeSpaceID
        let session = Self.makeSession(workingDirectory: workingDirectory, accentIndex: sessions.count)
        withSpace(targetID) { space in
            space.pinnedItems.append(.tab(session))
        }
        // One atomic transition (or same-space selection landing): the new
        // tab is the final selection when the sweep is aimed.
        activateSpace(targetID, selecting: session.id)
    }

    /// Background CLI changes must not switch spaces or take focus from
    /// the terminal that issued the command.
    func addSpaceFromCLI(_ name: String) -> UUID {
        let space = SidebarSpace(name: name)
        spaces.append(space)
        save()
        return space.id
    }

    func addFolderFromCLI(_ name: String, in spaceID: UUID, parent: UUID?) -> UUID {
        let folder = TerminalFolder(title: name)
        withSpace(spaceID) { space in
            if let parent {
                space.modifyFolder(parent) { $0.items.append(.folder(folder)) }
            } else {
                space.pinnedItems.append(.folder(folder))
            }
        }
        save()
        return folder.id
    }

    /// `enso run` already owns a PTY. `enso create tab` instead gets the
    /// same integrated shell as ⌘N, mounted even for a background tab.
    func addServerTab(_ tab: TerminalSession, in spaceID: UUID, folder: UUID? = nil,
                      command: String? = nil) {
        withSpace(spaceID) { space in
            if let folder {
                space.modifyFolder(folder) { $0.items.append(.tab(tab)) }
            } else {
                space.pinnedItems.append(.tab(tab))
            }
        }
        save()
        if tab.externalTerminal == nil, persistToDisk {
            wireSurfaceCallbacks(GhosttySurfaceManager.shared.view(for: tab, command: command), for: tab.id)
        }
    }

    func serverTerminalEnded(_ id: UUID) {
        guard !stateFileIsReadOnly, sessions.contains(where: { $0.id == id && !$0.isSleeping }) else { return }
        removeTabs([id], stopTerminals: false)
    }

    /// Palette "New Terminal in Current Folder": inherits the given working
    /// directory (the selected tab's cwd) and lands beside the selection —
    /// inside the same folder when the selected tab is filed under one,
    /// otherwise immediately after it among the loose tabs. A selected split pane counts as its whole group: the new
    /// tab lands after the container's LAST member, because inserting
    /// between members would break the adjacent run the sidebar (and the
    /// drop projection) renders the group as. Falls back to a loose append
    /// when nothing is selected.
    func createSession(besideSelectionWithWorkingDirectory workingDirectory: String?) {
        guard let selectedID = selection else {
            createSession(workingDirectory: workingDirectory)
            return
        }
        let session = Self.makeSession(workingDirectory: workingDirectory, accentIndex: sessions.count)
        let anchorID = splitRunEnd(after: selectedID)

        for spaceIndex in spaces.indices {
            var inserted = false
            var revealFolderID: TerminalFolder.ID?

            if let itemIndex = spaces[spaceIndex].pinnedItems.firstIndex(where: { $0.id == anchorID }) {
                spaces[spaceIndex].pinnedItems.insert(.tab(session), at: itemIndex + 1)
                inserted = true
            } else {
                spaces[spaceIndex].modifyFolders { folder in
                    guard !inserted,
                          let index = folder.items.firstIndex(where: { $0.id == anchorID }) else {
                        return
                    }
                    folder.items.insert(.tab(session), at: index + 1)
                    revealFolderID = folder.id
                    inserted = true
                }
            }

            guard inserted else { continue }
            // Reveal the new tab even if its folder (or any ancestor of
            // it) was collapsed.
            if let revealFolderID {
                expandFolderPath(to: revealFolderID)
            }
            activateSpace(spaces[spaceIndex].id, selecting: session.id)
            return
        }

        // Selection vanished mid-flight; don't drop the new tab.
        createSession(workingDirectory: workingDirectory)
    }

    /// New terminal inside a folder. Continues in the given working
    /// directory when one is passed (⌘N inheriting the active tab's cwd);
    /// otherwise in the working directory of the folder's most recently
    /// active tab. An empty folder falls back to the directory remembered
    /// from its last departed tab (see `rememberWorkingDirectory`), and
    /// only then to home — a folder is a project, and losing every tab
    /// shouldn't lose the project.
    func createSession(inFolder folderID: TerminalFolder.ID, workingDirectory: String? = nil) {
        for spaceIndex in spaces.indices {
            guard let folder = spaces[spaceIndex].allFolders.first(where: { $0.id == folderID }) else {
                continue
            }
            let cwd = workingDirectory
                ?? folder.allSessions.max(by: { $0.lastActivity < $1.lastActivity })?.workingDirectory
                ?? Self.existingDirectory(folder.lastWorkingDirectory)
            let session = Self.makeSession(workingDirectory: cwd, accentIndex: sessions.count)
            spaces[spaceIndex].modifyFolder(folderID) { $0.items.append(.tab(session)) }
            // Reveal the new tab even if the folder (or any ancestor) was
            // collapsed.
            expandFolderPath(to: folderID)
            activateSpace(spaces[spaceIndex].id, selecting: session.id)
            return
        }
    }

    /// An empty folder at the top of the space, open and in view. Without a
    /// title it's called New Folder and starts being named in the sidebar.
    /// Nothing is made on disk, and the selected tab stays selected.
    @discardableResult
    func createFolder(inSpace spaceID: SidebarSpace.ID? = nil, title: String? = nil) -> TerminalFolder.ID {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let folder = TerminalFolder(title: trimmed.isEmpty ? "New Folder" : trimmed)
        let targetID = spaceID ?? activeSpaceID
        withSpace(targetID) { $0.pinnedItems.insert(.folder(folder), at: 0) }
        showTop(ofSpace: targetID)
        save()
        if trimmed.isEmpty {
            renameRequest = .folder(folder.id)
        }
        return folder.id
    }

    // MARK: - Archiving folders

    /// Asks the space's page to scroll to its top; a new value each time.
    struct SidebarTopRequest: Equatable {
        let spaceID: SidebarSpace.ID
        let id = UUID()
    }

    @Published private(set) var sidebarTopRequest: SidebarTopRequest?

    /// What just landed at the top of the space must be seen there: the
    /// sidebar shows, the filter turns off and the list scrolls up.
    private func showTop(ofSpace spaceID: SidebarSpace.ID) {
        if !isSidebarVisible { isSidebarVisible = true }
        if sidebarViewMode != .folders { sidebarViewMode = .folders }
        sidebarTopRequest = SidebarTopRequest(spaceID: spaceID)
    }

    /// Takes the folder, with its subfolders and tabs, out of everything
    /// that shows tabs and puts it first in its space's archive. Its tabs go
    /// to sleep, so their conversations resume when they're next opened. The
    /// confirmation for a busy agent belongs to the caller.
    func archiveFolder(_ folderID: TerminalFolder.ID) {
        guard let spaceIndex = spaces.firstIndex(where: { $0.pinnedItems.firstFolder(folderID) != nil }),
              let folder = spaces[spaceIndex].pinnedItems.firstFolder(folderID) else { return }
        let ids = Set(folder.allSessions.map(\.id))

        // Before the sleep, whose own handoff would go to the last used tab.
        if let selection, ids.contains(selection) {
            let next = activeSpace.sessions.first { !ids.contains($0.id) }?.id
            setSelection(next, waking: false)
            multiSelection = next.map { [$0] } ?? []
        }
        multiSelection.subtract(ids)
        putToSleep(sessionIDs: ids)

        // A split layout comes back with the folder, unless part of it stays.
        for container in splitContainers {
            let inside = ids.intersection(container.memberIDs)
            if !inside.isEmpty, inside.count < container.memberIDs.count {
                removeFromSplitContainers(inside)
            }
        }

        guard var archived = spaces[spaceIndex].pinnedItems.removeFolder(folderID) else { return }
        if archived.lastWorkingDirectory == nil {
            archived.lastWorkingDirectory = archived.allSessions
                .max { $0.lastActivity < $1.lastActivity }?.workingDirectory
        }
        spaces[spaceIndex].archivedFolders.insert(archived, at: 0)
        if let last = spaces[spaceIndex].lastSelection, ids.contains(last) {
            spaces[spaceIndex].lastSelection = nil
        }
        save()
    }

    /// Brings an archived folder back to the top of its space, open, with
    /// everything that was in it. Its tabs stay asleep until they're opened.
    func restoreFolder(_ folderID: TerminalFolder.ID) {
        for index in spaces.indices {
            guard let position = spaces[index].archivedFolders.firstIndex(where: { $0.id == folderID }) else { continue }
            let folder = spaces[index].archivedFolders.remove(at: position)
            spaces[index].pinnedItems.insert(.folder(folder), at: 0)
            collapsedFolderIDs.remove(folderID)
            showTop(ofSpace: spaces[index].id)
            save()
            return
        }
    }

    /// A directory picked in Finder: the active space's folder for it comes
    /// to the top, out of the archive if need be. Otherwise it gets a new
    /// folder there, with a terminal opened in it.
    func openFolder(forDirectory path: String) {
        let wanted = Self.canonicalPath(path)
        let matches = { (folder: TerminalFolder) in
            folder.lastWorkingDirectory.map(Self.canonicalPath) == wanted
        }
        if let here = activeSpace.allFolders.first(where: matches) {
            // A subfolder stays where it was filed; what holds it comes up.
            guard let chain = activeSpace.pinnedItems.folderPath(to: here.id), let top = chain.first else { return }
            withSpace(activeSpaceID) { space in
                guard let folder = space.pinnedItems.removeFolder(top) else { return }
                space.pinnedItems.insert(.folder(folder), at: 0)
            }
            collapsedFolderIDs.subtract(chain)
            showTop(ofSpace: activeSpaceID)
            save()
        } else if let archived = activeSpace.archivedFolders.first(where: matches) {
            restoreFolder(archived.id)
        } else {
            let folder = TerminalFolder(title: (path as NSString).lastPathComponent, lastWorkingDirectory: path)
            withSpace(activeSpaceID) { $0.pinnedItems.insert(.folder(folder), at: 0) }
            showTop(ofSpace: activeSpaceID)
            createSession(inFolder: folder.id, workingDirectory: path)
        }
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).resolvingSymlinksInPath().path
    }

    /// Deleting a space ends its archive too. Its tabs have no terminals
    /// left, so what goes is the saved conversations.
    private func discardArchivedTabs(_ ids: Set<TerminalSession.ID>) {
        guard !ids.isEmpty else { return }
        ids.forEach { sleepStops[$0] = nil }
        if persistToDisk, !stateFileIsReadOnly {
            AgentSessionStore.shared.removeRecords(forTabs: ids)
        }
    }

    /// Moves the given sessions into a new pinned folder in the given space.
    func createFolder(with sessionIDs: Set<TerminalSession.ID>, inSpace spaceID: SidebarSpace.ID) {
        let moved = removeSessions(with: sessionIDs)
        guard !moved.isEmpty else { return }
        withSpace(spaceID) { space in
            space.pinnedItems.append(
                .folder(TerminalFolder(title: "Folder \(space.pinnedFolders.count + 1)", sessions: moved))
            )
        }
        save()
    }

    /// Bulk collapse/expand of a space's folders from the space header menu.
    func collapseAllFolders(inSpace spaceID: SidebarSpace.ID) {
        guard let space = spaces.first(where: { $0.id == spaceID }) else { return }
        collapsedFolderIDs.formUnion(space.allFolders.map(\.id))
        save()
    }

    func expandAllFolders(inSpace spaceID: SidebarSpace.ID) {
        guard let space = spaces.first(where: { $0.id == spaceID }) else { return }
        collapsedFolderIDs.subtract(space.allFolders.map(\.id))
        save()
    }

    /// The sidebar row's disclosure toggle.
    func toggleFolderExpansion(_ folderID: TerminalFolder.ID) {
        if collapsedFolderIDs.contains(folderID) {
            collapsedFolderIDs.remove(folderID)
        } else {
            collapsedFolderIDs.insert(folderID)
        }
        save()
    }

    /// Reopens a dropped folder if it was expanded before its drag
    /// collapsed it, then commits the post-drag truth: the drop's own save
    /// ran while the transient drag collapse was still in place.
    func restoreFolderExpansionAfterDrag(_ folderID: TerminalFolder.ID) {
        if sidebarDragFolderWasExpanded {
            collapsedFolderIDs.remove(folderID)
        }
        save()
    }

    /// Expands every folder in the given set — a dropped tab must stay
    /// visible, so its landing folder and all collapsed ancestors open.
    func expandFolders(_ folderIDs: some Sequence<TerminalFolder.ID>) {
        collapsedFolderIDs.subtract(folderIDs)
        save()
    }

    /// Expands the folder and every ancestor above it, so a row revealed
    /// inside a nested folder is actually visible — clearing only the
    /// folder's own flag would leave it hidden under a collapsed parent.
    private func expandFolderPath(to folderID: TerminalFolder.ID) {
        for space in spaces {
            guard let path = space.pinnedItems.folderPath(to: folderID) else { continue }
            collapsedFolderIDs.subtract(path)
            save()
            return
        }
    }

    private static func makeSession(workingDirectory: String? = nil, accentIndex: Int = 0) -> TerminalSession {
        TerminalSession(
            title: "Terminal",
            workingDirectory: workingDirectory ?? NSHomeDirectory(),
            status: .running,
            accent: .cycling(index: accentIndex)
        )
    }

    // MARK: - Splits

    /// The container the given tab is a pane of, if any.
    func splitContainer(containing sessionID: TerminalSession.ID) -> SplitContainer? {
        splitContainers.first { $0.tree.contains(sessionID) }
    }

    // A split group's members render as ONE adjacent run in the sidebar, so
    // insertions near a member must aim at the run's edges, never between
    // members. These resolve a member to its run's first/last row (in the
    // containing space's display order); a tab outside any container is its
    // own boundary.

    /// The first member of the target's split run — where "insert before
    /// this member" lands when the inserted tabs aren't part of the group.
    private func splitRunStart(before targetID: TerminalSession.ID) -> TerminalSession.ID {
        guard let container = splitContainer(containing: targetID),
              let space = spaces.first(where: { $0.sessions.contains { $0.id == targetID } }),
              let first = space.sessions.first(where: { container.tree.contains($0.id) })
        else { return targetID }
        return first.id
    }

    /// The last member of the target's split run — where "insert after this
    /// member" (split siblings, new-tab-beside-selection) lands.
    private func splitRunEnd(after targetID: TerminalSession.ID) -> TerminalSession.ID {
        guard let container = splitContainer(containing: targetID),
              let space = spaces.first(where: { $0.sessions.contains { $0.id == targetID } }),
              let last = space.sessions.last(where: { container.tree.contains($0.id) })
        else { return targetID }
        return last.id
    }

    /// ⌘D / ⇧⌘D: splits the focused pane. A split creates a NEW real tab —
    /// its own sidebar row, session, and shell (spawned in the split pane's
    /// working directory) — and groups it with the source tab in a split
    /// container. Splitting an unsplit tab starts a container; splitting a
    /// pane of an existing container grows its tree in place.
    ///
    /// The new row is inserted right after the container's last member (or
    /// after the source tab when unsplit), so members always sit adjacent
    /// in the sidebar in creation order — the flat stack the container
    /// renders, regardless of split geometry.
    func splitSelection(direction: SplitDirection) {
        guard let selection, let source = selectedSession else { return }
        // ⌘D on a sleeping tab means "I want to work here": wake it first,
        // so the split opens with both panes live instead of one card
        // still asleep beside the fresh shell.
        if source.isSleeping {
            wake(sessionID: selection)
        }
        let session = Self.makeSession(
            workingDirectory: source.workingDirectory,
            accentIndex: sessions.count
        )

        let existing = splitContainer(containing: selection)
        let anchorID = splitRunEnd(after: selection)

        insertSession(session, after: anchorID)

        if let existing,
           let index = splitContainers.firstIndex(where: { $0.id == existing.id }),
           let grown = existing.tree.inserting(session.id, splitting: selection, direction: direction) {
            splitContainers[index].tree = grown
        } else {
            splitContainers.append(SplitContainer(tree: .split(SplitBranch(
                direction: direction,
                ratio: 0.5,
                first: .leaf(selection),
                second: .leaf(session.id)
            ))))
        }

        // Focus follows the new pane, like every terminal's split behavior.
        activateSpace(activeSpaceID, selecting: session.id)
    }

    /// Divider drag ended: rewrites one split's ratio. Called ONCE per
    /// drag, on mouse-up — the drag itself is laid out locally by the
    /// AppKit host (see SplitLayoutHostView), so the store's @Published
    /// containers (and every sidebar row observing them) never hear about
    /// individual mouse events. Persistence follows via `commitSplitLayout`.
    func updateSplitRatio(containerID: SplitContainer.ID, path: SplitPath, ratio: Double) {
        guard let index = splitContainers.firstIndex(where: { $0.id == containerID }) else { return }
        splitContainers[index].tree = splitContainers[index].tree.updatingRatio(at: path, to: ratio)
    }

    /// Divider drag ended: persist the final ratios.
    func commitSplitLayout() {
        save()
    }

    /// Inserts a session immediately after the anchor row, in whatever
    /// collection (loose or in a folder) the anchor lives — the split
    /// sibling lands beside its source wherever that is. Falls back to a
    /// loose tab at the end if the anchor vanished mid-flight.
    private func insertSession(_ session: TerminalSession, after anchorID: TerminalSession.ID) {
        for spaceIndex in spaces.indices {
            if let itemIndex = spaces[spaceIndex].pinnedItems.firstIndex(where: { $0.id == anchorID }) {
                spaces[spaceIndex].pinnedItems.insert(.tab(session), at: itemIndex + 1)
                return
            }
            var inserted = false
            var revealFolderID: TerminalFolder.ID?
            spaces[spaceIndex].modifyFolders { folder in
                guard !inserted,
                      let index = folder.items.firstIndex(where: { $0.id == anchorID }) else {
                    return
                }
                folder.items.insert(.tab(session), at: index + 1)
                revealFolderID = folder.id
                inserted = true
            }
            if inserted {
                // A pane born into a collapsed folder must be visible.
                if let revealFolderID {
                    expandFolderPath(to: revealFolderID)
                }
                return
            }
        }
        withSpace(activeSpaceID) { $0.pinnedItems.append(.tab(session)) }
    }

    /// Removes the given tabs from any split trees they are panes of;
    /// neighbors absorb the space, and a container down to one member
    /// dissolves — its last tab returns to being a plain sidebar row.
    /// Called for closes AND for moves (pin/unpin, drag, move-to-space,
    /// into-folder): a tab relocated away from its group leaves the split,
    /// which keeps every container's members co-located and adjacent.
    private func removeFromSplitContainers(_ sessionIDs: Set<TerminalSession.ID>) {
        guard !sessionIDs.isEmpty else { return }
        var changed = false
        for index in splitContainers.indices {
            var tree: SplitNode? = splitContainers[index].tree
            for id in sessionIDs where tree?.contains(id) == true {
                tree = tree?.removing(id)
                changed = true
            }
            // A fully emptied tree collapses to a dead single leaf, which
            // the dissolve pass below removes along with every other
            // container left under two members.
            splitContainers[index].tree = tree ?? .leaf(UUID())
        }
        guard changed else { return }
        splitContainers.removeAll { $0.memberIDs.count < 2 }
    }

    /// Drops membership for tabs that no longer exist anywhere (stale state
    /// files, whole-space deletion) and dissolves containers left with a
    /// single member.
    private func pruneSplitContainerMembership() {
        let live = Set(knownSessions.map(\.id))
        let stale = splitContainers
            .flatMap(\.memberIDs)
            .filter { !live.contains($0) }
        removeFromSplitContainers(Set(stale))
    }

    // MARK: - Pinning / moving

    func insert(_ id: UUID, after anchor: UUID) {
        guard id != anchor, sessions.contains(where: { $0.id == anchor }) else { return }
        let sameSplit = splitContainer(containing: anchor)?.tree.contains(id) == true
        guard let tab = removeSessions(with: [id], leavingSplits: !sameSplit).first else { return }
        insertSession(tab, after: sameSplit ? anchor : splitRunEnd(after: anchor))
        save()
    }

    func finishSidebarMove() {
        let remaining = Set(activeSpace.sessions.map(\.id))
        multiSelection.formIntersection(remaining)
        if let selection, !remaining.contains(selection) {
            setSelection(landingSelection(in: activeSpace), waking: false)
        }
        for index in spaces.indices {
            if let old = spaces[index].lastSelection, !spaces[index].sessions.contains(where: { $0.id == old }) {
                spaces[index].lastSelection = nil
            }
        }
        save()
    }

    /// Moves the tabs to the end of the space's list, as loose tabs: out
    /// of a folder, or over from another space.
    func moveToEnd(_ sessionIDs: Set<TerminalSession.ID>, ofSpace spaceID: SidebarSpace.ID) {
        let moved = removeSessions(with: sessionIDs)
        guard !moved.isEmpty else { return }
        withSpace(spaceID) { space in
            space.pinnedItems.append(contentsOf: moved.map(SidebarPinnedItem.tab))
        }
        save()
    }

    func move(_ sessionIDs: Set<TerminalSession.ID>, toFolder folderID: TerminalFolder.ID) {
        guard spaces.contains(where: { $0.allFolders.contains { $0.id == folderID } }) else { return }
        let moved = removeSessions(with: sessionIDs)
        guard !moved.isEmpty else { return }
        for spaceIndex in spaces.indices {
            if spaces[spaceIndex].modifyFolder(folderID, {
                $0.items.append(contentsOf: moved.map(SidebarPinnedItem.tab))
            }) {
                break
            }
        }
        save()
    }

    /// Reorders: moves sessions so they sit immediately before the target row,
    /// in whatever container (loose or in a folder) the target lives.
    func insert(_ sessionIDs: Set<TerminalSession.ID>, before targetID: TerminalSession.ID) {
        guard !sessionIDs.contains(targetID) else { return }
        // A drag that starts and ends inside one split group — the anchor
        // AND every dragged tab are members of the same container — is a
        // pure reorder of the group's rows, and the split must survive it.
        // Anything anchored outside the group stays a real relocation and
        // ejects as usual.
        let withinOwnSplitGroup = splitContainer(containing: targetID).map { container in
            sessionIDs.allSatisfy { container.tree.contains($0) }
        } ?? false
        let moved = removeSessions(with: sessionIDs, leavingSplits: !withinOwnSplitGroup)
        guard !moved.isEmpty else { return }

        // Outsiders must never land BETWEEN two members of a split group —
        // the sidebar renders members as one adjacent run. A drop anchored
        // on a mid-run member snaps to the front of the run (the resolver
        // proposes run boundaries already; this is the structural backstop
        // for any other caller).
        let anchorID = withinOwnSplitGroup ? targetID : splitRunStart(before: targetID)

        for spaceIndex in spaces.indices {
            if let itemIndex = spaces[spaceIndex].pinnedItems.firstIndex(where: { $0.id == anchorID }) {
                spaces[spaceIndex].pinnedItems.insert(
                    contentsOf: moved.map(SidebarPinnedItem.tab), at: itemIndex
                )
                save()
                return
            }
            var insertedInFolder = false
            spaces[spaceIndex].modifyFolders { folder in
                guard !insertedInFolder,
                      let index = folder.items.firstIndex(where: { $0.id == anchorID }) else {
                    return
                }
                folder.items.insert(contentsOf: moved.map(SidebarPinnedItem.tab), at: index)
                insertedInFolder = true
            }
            if insertedInFolder {
                save()
                return
            }
        }

        // Target vanished mid-drag; don't lose the sessions.
        withSpace(activeSpaceID) { space in
            space.pinnedItems.append(contentsOf: moved.map(SidebarPinnedItem.tab))
        }
        save()
    }

    /// Reorders: moves sessions so they sit immediately before the given
    /// folder row, as its siblings — in the space's top level or, for a
    /// nested folder, in its parent folder — wherever that folder lives.
    func insertLoosePinned(_ sessionIDs: Set<TerminalSession.ID>, beforeFolder folderID: TerminalFolder.ID) {
        let moved = removeSessions(with: sessionIDs)
        guard !moved.isEmpty else { return }
        for spaceIndex in spaces.indices {
            if spaces[spaceIndex].pinnedItems.insert(
                moved.map(SidebarPinnedItem.tab), beforeItem: folderID
            ) {
                save()
                return
            }
        }
        // Anchor vanished mid-drag; don't lose the sessions.
        withSpace(activeSpaceID) { space in
            space.pinnedItems.append(contentsOf: moved.map(SidebarPinnedItem.tab))
        }
        save()
    }

    /// Removes matching sessions from every space and returns them in display order.
    /// `leavingSplits` controls the split side effect: true (every close and
    /// real relocation) ejects the removed tabs from their containers; false
    /// is reserved for the intra-group reorder (see `insert(_:before:)`),
    /// where the rows only swap places inside their own split group and the
    /// container must survive the round trip.
    private func removeSessions(
        with sessionIDs: Set<TerminalSession.ID>, leavingSplits: Bool = true
    ) -> [TerminalSession] {
        var moved: [TerminalSession] = []
        for index in spaces.indices {
            // One depth-first pass over the pinned tree keeps display order.
            moved += Self.extractSessions(sessionIDs, from: &spaces[index].pinnedItems)
        }
        // Leaving one's spot usually means leaving one's split: closes and
        // relocations (pin/unpin, drag to a new home, move to folder/space)
        // exit the container so members always stay adjacent. The exception
        // is the intra-group reorder, which shuffles rows WITHIN their own
        // group and passes leavingSplits: false. Splits never re-home a
        // session through this path (they insert directly), so this can't
        // misfire.
        if leavingSplits {
            removeFromSplitContainers(sessionIDs)
        }
        return moved
    }

    /// Detaches matching tabs from one item tree, at every depth, returning
    /// them in display order. Each folder losing direct tabs remembers its
    /// most recently active tab's cwd first, so even the last tab leaving
    /// (close, expiry, move-out) keeps the folder's project directory.
    private static func extractSessions(
        _ sessionIDs: Set<TerminalSession.ID>,
        from items: inout [SidebarPinnedItem]
    ) -> [TerminalSession] {
        var moved: [TerminalSession] = []
        for index in items.indices {
            switch items[index] {
            case .tab(let session):
                if sessionIDs.contains(session.id) {
                    moved.append(session)
                }
            case .folder(var folder):
                let losesDirectTab = folder.sessions.contains { sessionIDs.contains($0.id) }
                if losesDirectTab,
                   let lastActive = folder.sessions.max(by: { $0.lastActivity < $1.lastActivity }) {
                    folder.lastWorkingDirectory = lastActive.workingDirectory
                }
                moved += extractSessions(sessionIDs, from: &folder.items)
                items[index] = .folder(folder)
            }
        }
        items.removeAll { item in
            if case .tab(let session) = item { return sessionIDs.contains(session.id) }
            return false
        }
        return moved
    }

    // MARK: - Closing

    /// Whether the palette's close slot puts the selected tab to sleep
    /// instead of closing it: awake tabs get the two-step exit —
    /// sleep first (which hands the workspace back to the previous tab),
    /// close the sleeping tab second — so the palette's one visible verb
    /// can never silently destroy a tab or the saved conversation a
    /// sleep promised to keep. NOT a ⌘W predicate: ⌘W closes outright (it
    /// runs the close confirmation instead), so the palette drops the ⌘W
    /// caption whenever this is true. The palette reads this to title the
    /// command and pick the matching confirmation.
    var selectedTabSleepsInsteadOfClosing: Bool {
        guard let selection,
              let session = sessions.first(where: { $0.id == selection }) else { return false }
        return !session.isSleeping
    }

    /// The palette's close slot. The caller runs the matching confirmation
    /// first — sleep's when selectedTabSleepsInsteadOfClosing says the
    /// close is really a sleep, close's otherwise; this just performs.
    func closeSelectedSession() {
        guard let selection else { return }
        if selectedTabSleepsInsteadOfClosing {
            putToSleep(sessionID: selection)
        } else {
            close(sessionID: selection)
        }
    }

    func close(sessionID: TerminalSession.ID) {
        close(sessionIDs: [sessionID])
    }

    func close(sessionIDs: Set<TerminalSession.ID>) {
        removeTabs(sessionIDs, stopTerminals: true)
    }

    private func removeTabs(_ sessionIDs: Set<TerminalSession.ID>, stopTerminals: Bool) {
        let orderedActive = activeSpace.sessions
        let anchorIndex = orderedActive.firstIndex { sessionIDs.contains($0.id) }

        // Closing the focused pane of a split keeps focus inside the split:
        // the nearest surviving member (by sidebar order) takes over,
        // instead of the generic next-row fallback jumping outside the
        // container. Resolved before removal — membership is gone after.
        var splitFallback: TerminalSession.ID?
        if let selection, sessionIDs.contains(selection),
           let container = splitContainer(containing: selection),
           let selectionIndex = orderedActive.firstIndex(where: { $0.id == selection }) {
            let survivors = orderedActive.enumerated()
                .filter { container.tree.contains($0.element.id) && !sessionIDs.contains($0.element.id) }
            // Prefer an awake survivor: the handoff must not park the user
            // on a sleeping pane while awake ones exist. A fully sleeping
            // container still hands over to its nearest member — shown as
            // the sleeping card, never woken by the handoff.
            let awake = survivors.filter { !$0.element.isSleeping }
            splitFallback = (awake.isEmpty ? survivors : awake)
                .min { abs($0.offset - selectionIndex) < abs($1.offset - selectionIndex) }?
                .element.id
        }

        for id in sessionIDs {
            GhosttySurfaceManager.shared.closeSurface(for: id)
            if persistToDisk { EnsoServerEvents.shared.forget(id) }
            sleepStops[id] = nil
            if stopTerminals, persistToDisk, let tab = sessions.first(where: { $0.id == id }) {
                EnsoServer.stop(tab.serverTarget)
            }
        }
        if persistToDisk, !stateFileIsReadOnly {
            // A closed tab can never resume its agent conversation — but
            // only when we trust our own view of the state file. On a
            // read-only launch the tabs on screen may be a fraction of the
            // real set, and dropping records per close would leak the
            // newer build's conversations one tab at a time.
            AgentSessionStore.shared.removeRecords(forTabs: sessionIDs)
        }
        // Nor can its attention notification lead anywhere; drop any
        // delivered banner along with the tab.
        for id in sessionIDs {
            onAttentionCleared?(id)
        }
        _ = removeSessions(with: sessionIDs)
        multiSelection.subtract(sessionIDs)

        if let selection, sessionIDs.contains(selection) {
            let remaining = activeSpace.sessions
            if remaining.isEmpty {
                setSelection(nil, waking: false)
            } else if let splitFallback {
                setSelection(splitFallback, waking: false)
            } else {
                // Prefer an awake row for the handoff; a close is not a
                // pick, so even the only-sleeping-rows-left case lands
                // non-waking and shows the sleeping card.
                let awake = remaining.filter { !$0.isSleeping }
                let pool = awake.isEmpty ? remaining : awake
                setSelection(pool[min(anchorIndex ?? 0, pool.count - 1)].id, waking: false)
            }
        }
        save()
    }

    // MARK: - Sleep / wake

    // The sleeping card stays up until the old terminal is confirmed gone.
    // In particular, the host must not mount a surface while a kill by name
    // is still in flight. A second wake joins the first one.
    private var sleepStops: [UUID: Task<Bool, Never>] = [:]
    private var waking: Set<UUID> = []
    var stopForSleep: ((UUID) -> Task<Bool, Never>)?

    private func stopSleepingTab(_ id: UUID) -> Task<Bool, Never> {
        if let stopForSleep { return stopForSleep(id) }
        guard let tab = sessions.first(where: { $0.id == id }) else { return Task { false } }
        return EnsoServer.stop(tab.serverTarget)
    }

    /// Tabs never die from their row affordance — they go to sleep:
    /// the shell (and anything running in it) ends to free resources, but
    /// the tab keeps its row, its working directory, and — via
    /// AgentSessionStore — the agent conversation to resume on wake.
    /// Sleep is strictly per tab: a pane of a split sleeps alone, its
    /// siblings keep running and its region shows the in-pane sleeping
    /// card. Sleeping the selected tab hands the workspace to the
    /// previously used tab (per-space MRU, non-waking): sleeping a tab
    /// says "done here for now", so the workspace returns to what the
    /// user was doing instead of parking on the sleeping card. The
    /// focused pane of a split hands over inside the split instead — the
    /// nearest awake sibling, same handoff as close() — since its region
    /// keeps showing the in-pane card and a selected pane with no surface
    /// would leave the keyboard pointing at nothing while the focus ring
    /// crowned the moon. With nothing awake to hand to anywhere, the
    /// selection stays put on the moon: a jump to some other sleeping
    /// card would read as waking it. Background sleeps (a non-selected
    /// tab's context menu) never touch selection. One
    /// plain entry point on purpose, so a future auto-sleep (idle timeout,
    /// sleep-on-quit) can call it too. The set form exists for bulk
    /// context-menu sleeps — one marker write for the whole batch.
    func putToSleep(sessionIDs: Set<TerminalSession.ID>) {
        let targets = sessionIDs.filter { id in
            sessions.first { $0.id == id }?.isSleeping == false
        }
        guard !targets.isEmpty else { return }

        // Resolved before the targets are marked sleeping — the fallback
        // must only consider siblings that stay awake.
        var splitFallback: TerminalSession.ID?
        if let selection, targets.contains(selection),
           let container = splitContainer(containing: selection) {
            let orderedActive = activeSpace.sessions
            if let selectionIndex = orderedActive.firstIndex(where: { $0.id == selection }) {
                splitFallback = orderedActive.enumerated()
                    .filter {
                        container.tree.contains($0.element.id)
                            && !targets.contains($0.element.id)
                            && !$0.element.isSleeping
                    }
                    .min { abs($0.offset - selectionIndex) < abs($1.offset - selectionIndex) }?
                    .element.id
            }
        }

        // The general handoff, also resolved before marking: sleeping the
        // selected tab returns the workspace to the previously used tab
        // (per-space MRU). Awake non-targets only — the handoff must not
        // park the user on some other sleeping card (or wake it); with
        // nothing awake left the selection stays put and the slept tab's
        // own card is the feedback. A split member prefers its sibling
        // handoff above and only falls through here when the whole
        // container is going dark.
        var recencyFallback: TerminalSession.ID?
        if let selection, targets.contains(selection) {
            recencyFallback = recencyOrderedSessions(inSpace: activeSpaceID)
                .first { !targets.contains($0.id) && !$0.isSleeping }?.id
        }

        if persistToDisk {
            // One store call for the whole group (one marker write).
            // Remember which agent to resume before the shells die; only
            // adapter-backed agents (claude, codex) can come back, and the
            // dormant fallback for a never-woken tab lives in recordSleep.
            let agentsByTab = targets.reduce(into: [UUID: TabProcess?]()) { result, id in
                let running = sessions.first(where: { $0.id == id })?.runningProcess
                result[id] = running.flatMap { process in
                    AgentSessionAdapterRegistry.all.contains { $0.agentID == process.rawValue }
                        ? process : nil
                }
            }
            AgentSessionStore.shared.recordSleep(forTabs: agentsByTab)
        }
        for id in targets {
            // The ⌘+/⌘- zoom lives in the surface; read it before the
            // shell dies so the wake can respawn at the same size.
            let fontSize = GhosttySurfaceManager.shared.fontSize(for: id)
            GhosttySurfaceManager.shared.closeSurface(for: id)
            if persistToDisk { EnsoServerEvents.shared.forget(id) }
            if persistToDisk || stopForSleep != nil {
                sleepStops[id] = stopSleepingTab(id)
            }
            // A sleeping tab's attention banner leads nowhere; drop it with
            // the dot.
            onAttentionCleared?(id)
            update(id) { item in
                item.isSleeping = true
                // The sleeping card's "what was running" summary, captured
                // before detection is cleared with the shell.
                item.sleepingProcess = item.runningProcess
                item.runningProcess = nil
                item.sleepingFontSize = fontSize
                item.status = .idle
                item.lastActivity = .now
            }
        }
        multiSelection.subtract(targets)
        if let handoff = splitFallback ?? recencyFallback {
            setSelection(handoff, waking: false)
        }
        save()
    }

    func putToSleep(sessionID: TerminalSession.ID) {
        putToSleep(sessionIDs: [sessionID])
    }

    /// Wakes a sleeping tab: clears the flags, then mounts its surface
    /// itself — a fresh shell in the saved working directory, consuming
    /// the wake restore so a saved agent conversation resumes in place.
    /// Per tab like sleep: a pane of a split wakes alone. The mount can't
    /// be left to the workspace host: it only renders the selection, so a
    /// background wake (context menu, palette) would otherwise clear the
    /// flag while the marker sat unconsumed and no shell ever spawned.
    func wake(sessionID: TerminalSession.ID) {
        guard sessions.contains(where: { $0.id == sessionID && $0.isSleeping }) else { return }
        guard persistToDisk || stopForSleep != nil else {
            finishWake(sessionID)
            return
        }
        guard waking.insert(sessionID).inserted else { return }
        // On relaunch there is no in-memory task. Confirm the previous
        // sleep completed, too, before consuming the saved conversation.
        let stop = sleepStops[sessionID] ?? stopSleepingTab(sessionID)
        Task { [weak self] in
            let stopped = await stop.value
            guard let self else { return }
            self.waking.remove(sessionID)
            self.sleepStops[sessionID] = nil
            guard self.sessions.contains(where: { $0.id == sessionID && $0.isSleeping }) else { return }
            if stopped {
                self.finishWake(sessionID)
            } else {
                let alert = NSAlert()
                alert.messageText = "Couldn’t wake this tab"
                alert.informativeText = "Enso Server couldn’t confirm that the previous terminal stopped. Your tab is saved. Try waking it again."
                alert.runModal()
            }
        }
    }

    private func finishWake(_ sessionID: TerminalSession.ID) {
        guard let sleeping = sessions.first(where: { $0.id == sessionID }),
              sleeping.isSleeping else { return }
        // Consumed by this wake's mount; cleared so a later fresh spawn
        // (quit restore of the awake tab) uses the config default again.
        let fontSize = sleeping.sleepingFontSize
        update(sessionID) { item in
            item.isSleeping = false
            // Wake opens a new Enso shell, never reruns an arbitrary CLI job.
            item.externalTerminal = nil
            item.sleepingProcess = nil
            item.sleepingFontSize = nil
            item.lastActivity = .now
        }
        save()
        // Idempotent for the visible tab: the host's next render asks for
        // the same surface this mount created.
        if let live = sessions.first(where: { $0.id == sessionID }) {
            mountWokenSurface(for: live, fontSize: fontSize)
        }
    }

    /// Injectable stand-in for the surface mount a wake performs — the
    /// real mount drives GhosttyRuntime, which unit tests can't host (see
    /// eagerRestoreSweepOverride for the pattern). nil in production.
    var wakeSurfaceMounter: ((TerminalSession) -> Void)?

    private func mountWokenSurface(for session: TerminalSession, fontSize: Float?) {
        if let wakeSurfaceMounter {
            wakeSurfaceMounter(session)
            return
        }
        // Unit stores drive no real surfaces, mirroring how they skip the
        // shared AgentSessionStore.
        guard persistToDisk else { return }
        wireSurfaceCallbacks(
            GhosttySurfaceManager.shared.view(for: session, fontSize: fontSize),
            for: session.id
        )
    }

    /// Committed selection of a sleeping tab wakes it — "click to wake"
    /// needs no extra plumbing anywhere tabs get picked. Guarded like
    /// recency and attention: Ctrl-Tab previews and setSelection's
    /// non-waking transitions pass through tabs the user never chose, and
    /// neither must spawn shells.
    private func wakeIfSleeping(_ sessionID: TerminalSession.ID?) {
        guard let sessionID, !isCyclingSelection, !suppressWakeOnSelection else { return }
        guard sessions.first(where: { $0.id == sessionID })?.isSleeping == true else { return }
        wake(sessionID: sessionID)
    }

    /// The agent still working in the tab, if one is — the gate for the
    /// put-to-sleep confirmation, per tab like sleep itself. "Working" is
    /// the best signal already live in the app: the agent CLI is the tab's
    /// foreground process and the attention dot hasn't marked it as waiting
    /// for the user. An agent sitting at its prompt in the focused tab
    /// reads as working too — over-warning beats killing a response
    /// mid-stream.
    func busyAgent(inTab sessionID: TerminalSession.ID) -> TabProcess? {
        guard let session = sessions.first(where: { $0.id == sessionID }),
              !session.isSleeping,
              session.status != .attention,
              let process = session.runningProcess,
              AgentSessionAdapterRegistry.all.contains(where: { $0.agentID == process.rawValue })
        else { return nil }
        return process
    }

    /// Reorders: moves a folder so it sits immediately before the given
    /// item (a tab or another folder), in whatever container — the space's
    /// top level or any folder at any depth — that item lives. An anchor
    /// inside the dragged folder's own subtree is refused: the resolver
    /// never proposes one, and the mutation must not create a cycle even
    /// for a stale/foreign target.
    func insertFolder(_ folderID: TerminalFolder.ID, beforeItem itemID: UUID) {
        guard folderID != itemID else { return }
        if let dragged = findFolder(folderID),
           dragged.contains(folderID: itemID)
               || dragged.allSessions.contains(where: { $0.id == itemID }) {
            return
        }
        guard let folder = removeFolder(folderID) else { return }
        for spaceIndex in spaces.indices {
            if spaces[spaceIndex].pinnedItems.insert([.folder(folder)], beforeItem: itemID) {
                save()
                return
            }
        }
        // Anchor vanished mid-drag; don't lose the folder.
        withSpace(activeSpaceID) { $0.pinnedItems.append(.folder(folder)) }
        save()
    }

    /// Nests a folder inside another, appended at the end of the target's
    /// children — the "drop a folder onto a folder row" mutation. Refused
    /// when the target is the folder itself or anywhere in its subtree:
    /// the mutation-level backstop for the resolver's cycle prevention.
    func nestFolder(_ folderID: TerminalFolder.ID, insideFolder targetID: TerminalFolder.ID) {
        guard folderID != targetID else { return }
        guard let dragged = findFolder(folderID), !dragged.contains(folderID: targetID),
              findFolder(targetID) != nil else { return }
        guard let folder = removeFolder(folderID) else { return }
        for spaceIndex in spaces.indices {
            if spaces[spaceIndex].modifyFolder(targetID, { $0.items.append(.folder(folder)) }) {
                save()
                return
            }
        }
        // Target vanished mid-drag; don't lose the folder.
        withSpace(activeSpaceID) { $0.pinnedItems.append(.folder(folder)) }
        save()
    }

    func moveFolder(_ folderID: TerminalFolder.ID, toSpace spaceID: SidebarSpace.ID) {
        guard let folder = removeFolder(folderID) else { return }
        withSpace(spaceID) { $0.pinnedItems.append(.folder(folder)) }
        save()
    }

    /// The folder with the given ID, wherever it nests, across all spaces.
    private func findFolder(_ folderID: TerminalFolder.ID) -> TerminalFolder? {
        for space in spaces {
            if let folder = space.pinnedItems.firstFolder(folderID) { return folder }
        }
        return nil
    }

    private func removeFolder(_ folderID: TerminalFolder.ID) -> TerminalFolder? {
        for spaceIndex in spaces.indices {
            if let folder = spaces[spaceIndex].pinnedItems.removeFolder(folderID) {
                return folder
            }
        }
        return nil
    }

    func deleteFolder(_ folderID: TerminalFolder.ID) {
        // The folder row disappears but its children survive, in place —
        // tabs and subfolders splice into the containing list.
        for spaceIndex in spaces.indices {
            if spaces[spaceIndex].pinnedItems.dissolveFolder(folderID) { break }
        }
        collapsedFolderIDs.remove(folderID)
        save()
    }

    // MARK: - Sidebar drag and drop

    /// The payload of the sidebar drag currently in flight, recorded at drag
    /// start. Hover-time drop projection needs to know what's being dragged,
    /// but AppKit only hands over item providers at drop time. Store-level so
    /// it survives space switches mid-drag. A cancelled drag leaves it stale
    /// (there's no end-of-drag hook); the next drag start overwrites it.
    var activeSidebarDrag: SidebarDragPayload?
    /// Whether the folder in flight was expanded before its drag collapsed it.
    var sidebarDragFolderWasExpanded = false

    /// The single commit point for sidebar drops: maps a resolved drop target
    /// onto the store's mutations. Every target is anchor-based, so nothing
    /// here depends on the dragged rows' old positions.
    func applySidebarDrop(
        _ payload: SidebarDragPayload,
        target: SidebarDropTarget,
        inSpace spaceID: SidebarSpace.ID
    ) {
        switch (payload, target) {
        case (.tabs(let ids), .insertBefore(let anchor)):
            insert(Set(ids), before: anchor)
        case (.tabs(let ids), .insertLooseBefore(let folderID)):
            insertLoosePinned(Set(ids), beforeFolder: folderID)
        case (.tabs(let ids), .appendToEnd):
            moveToEnd(Set(ids), ofSpace: spaceID)
        case (.tabs(let ids), .appendToFolder(let folderID)),
             (.tabs(let ids), .intoFolder(let folderID)):
            move(Set(ids), toFolder: folderID)
        case (.folder(let folderID), .insertFolderBefore(let anchor)):
            insertFolder(folderID, beforeItem: anchor)
        case (.folder(let folderID), .intoFolder(let targetID)),
             (.folder(let folderID), .appendToFolder(let targetID)):
            // A folder dropped onto (or into the trailing gap of) another
            // folder nests inside it, appended at the end of its children.
            nestFolder(folderID, insideFolder: targetID)
        case (.folder(let folderID), .appendFolder):
            moveFolder(folderID, toSpace: spaceID)
        default:
            // The resolver never pairs a folder payload with a tab target or
            // vice versa; a mismatch means a stale/foreign drop. Ignore it.
            break
        }
    }

    // MARK: - Surface plumbing

    /// Wires a surface's event callbacks into the store. Called by the
    /// workspace host on every display pass and by the eager restore sweep,
    /// so a background-restored tab reports titles, cwd, and process
    /// detection — and closes on exit — exactly like a visible one.
    func wireSurfaceCallbacks(_ surfaceView: GhosttySurfaceView, for sessionID: TerminalSession.ID) {
        surfaceView.onTitleChange = { [weak self] title in
            self?.applyShellTitle(sessionID, title: title)
            TabAutoNamer.shared.noteActivity(sessionID)
        }
        surfaceView.onPwdChange = { [weak self] pwd in
            self?.updateWorkingDirectory(sessionID, to: pwd)
            TabAutoNamer.shared.noteActivity(sessionID)
        }
        let attachEnded: () -> Void = { [weak self] in
            if EnsoServer.takeExit(sessionID) {
                self?.removeTabs([sessionID], stopTerminals: false)
            } else {
                self?.rebuildLostTerminal(sessionID)
            }
        }
        surfaceView.onSurfaceClose = attachEnded
        surfaceView.onChildExited = attachEnded
        surfaceView.onDetachChord = { [weak self] in
            if let tab = self?.sessions.first(where: { $0.id == sessionID }) {
                EnsoServer.sendDetachChord(to: tab.serverTarget)
            }
        }
        surfaceView.onFocusGained = { [weak self] in
            self?.paneFocusDidGain(sessionID)
        }
    }

    /// Clicking a pane focuses its surface; the sidebar selection must
    /// follow so the highlighted row is always the focused pane. The
    /// first guard keeps programmatic focus (the host focusing the
    /// already-selected pane) from re-publishing selection during a view
    /// update. The second scopes the sync to SIBLINGS of the current
    /// selection: only panes of the rendered layout can be clicked, so a
    /// grant for any other tab is stale — the host's focus regrant for a
    /// Ctrl-Tab preview arriving after the cycle moved on (or committed
    /// elsewhere) — and following it would yank the workspace back into
    /// a split the user just left, re-ranking a pane nobody picked.
    func paneFocusDidGain(_ sessionID: TerminalSession.ID) {
        guard selection != sessionID else { return }
        guard let selection,
              splitContainer(containing: selection)?.tree.contains(sessionID) == true
        else { return }
        pickPane(sessionID)
    }

    /// THE pane pick — clicking a live pane's surface, clicking a sleeping
    /// pane's moon, or a sidebar row's plain click. Selection and
    /// multiSelection land TOGETHER: a pick replaces whatever set was
    /// highlighted, and a caller that assigned only `selection` would leave
    /// bulk context-menu actions aimed at rows the user has visibly moved
    /// on from. Waking on purpose — a pick is a genuine user visit, which
    /// is what the moon's click depends on.
    func pickPane(_ sessionID: TerminalSession.ID) {
        selection = sessionID
        multiSelection = [sessionID]
    }

    /// Delay between background restores so a launch with many agent tabs
    /// doesn't spawn every PTY and agent process in the same instant.
    private static let eagerRestoreStagger: TimeInterval = 1.0

    /// How eagerly sleeping agent tabs wake in the background — the
    /// "When Enso opens…" setting. The budget is global per launch, not per
    /// sweep: "wake my 5 most recent" promises at most five agent processes
    /// spawned unasked, and the cost being bounded (a resumed claude is a
    /// full Node process) is global, so space-hopping must not multiply it.
    /// Tabs past the budget stay asleep wearing the sidebar's dormant badge
    /// and wake on first visit.
    enum AgentWakePolicy: String {
        /// Nothing wakes unasked; every sleeping tab waits for its click.
        case onVisit
        /// The most recently used tabs wake right away, up to the count
        /// setting (the default).
        case recent
        /// Every restorable tab wakes, staggered.
        case all
    }

    static let agentWakePolicyDefaultsKey = "agentWakePolicy"
    static let agentWakeRecentCountDefaultsKey = "agentWakeRecentCount"
    static let defaultAgentWakeRecentCount = 5

    /// Background wakes already spent this launch. Only a tick that really
    /// wakes a tab counts — no-op ticks (tab closed, restore consumed) and
    /// click-driven restores spend nothing.
    private var agentWakesThisLaunch = 0

    /// Pure policy → budget mapping, separated so it is testable without
    /// touching UserDefaults.
    static func agentWakeBudget(policy: AgentWakePolicy, recentCount: Int, alreadyWoken: Int) -> Int {
        switch policy {
        case .onVisit: return 0
        case .recent: return max(0, recentCount - alreadyWoken)
        case .all: return .max
        }
    }

    /// The live remaining budget: settings are read on every ask so a
    /// mid-run change applies to the very next sweep.
    private var remainingAgentWakeBudget: Int {
        let defaults = UserDefaults.standard
        let policy = defaults.string(forKey: Self.agentWakePolicyDefaultsKey)
            .flatMap(AgentWakePolicy.init(rawValue:)) ?? .recent
        let count = defaults.object(forKey: Self.agentWakeRecentCountDefaultsKey) as? Int
            ?? Self.defaultAgentWakeRecentCount
        return Self.agentWakeBudget(policy: policy, recentCount: count, alreadyWoken: agentWakesThisLaunch)
    }

    /// Pending ticks of the sweep in flight; cancelled wholesale when a new
    /// sweep starts so warm-up effort always chases the active space.
    private var eagerRestoreTicks: [DispatchWorkItem] = []

    /// Injectable stand-in for the sweep the transition path schedules.
    /// The real sweep drives shared singletons (surface manager, agent
    /// session store) a unit test can't observe, so tests inject a recorder
    /// here to verify the transition invariant: exactly one sweep per space
    /// switch, scheduled after the final selection landed. nil in
    /// production.
    var eagerRestoreSweepOverride: (() -> Void)?

    private func scheduleEagerRestoreSweep() {
        if let eagerRestoreSweepOverride {
            eagerRestoreSweepOverride()
        } else {
            eagerlyRestoreAgentSessions()
        }
    }

    /// The active space's tabs the sweep will warm, most recently used
    /// first. lastActivity persists across launches, so the ordering favors
    /// the tabs the user is most likely to switch to right after the
    /// selected one. Scoped to the active space: that's where the user is
    /// looking, and other spaces' tabs get their sweep when their space
    /// becomes active. The pre-filter (injectable for tests) is cheap and
    /// precise — restorability was resolved once at bootstrap, so no
    /// transcript I/O happens here and no warm slot is spent on a tab that
    /// wouldn't actually resume.
    func eagerRestoreCandidates(
        mayRestore: ((TerminalSession.ID) -> Bool)? = nil,
        hasSurface: ((TerminalSession.ID) -> Bool)? = nil,
        budget: Int? = nil
    ) -> [TerminalSession] {
        // Resolved here, not as default arguments: the fallbacks read the
        // main-actor AgentSessionStore and this store's launch budget, and
        // only the method body carries that isolation.
        let mayRestore = mayRestore ?? { AgentSessionStore.shared.mayRestore(forTab: $0) }
        let hasSurface = hasSurface ?? {
            GhosttySurfaceManager.shared.existingView(for: $0) != nil
        }
        let budget = budget ?? remainingAgentWakeBudget
        return Array(
            activeSpace.sessions
                // Sleeping tabs wait for their click — a background warm-up
                // spawning their agent would defeat the sleep. A tab whose
                // surface already exists has nothing left to warm: its
                // shell is up, so picking it would spend a capped slot on
                // an idempotent no-op and starve a genuinely dormant tab.
                .filter {
                    $0.id != selection && !$0.isSleeping && !hasSurface($0.id) && mayRestore($0.id)
                }
                .sorted {
                    // Swift's sort is unstable, so equal lastActivity (bulk
                    // state imports, freshly seeded spaces) needs a stable
                    // secondary key — otherwise which tabs make the capped
                    // warm list could differ run to run.
                    $0.lastActivity != $1.lastActivity
                        ? $0.lastActivity > $1.lastActivity
                        : $0.id.uuidString < $1.id.uuidString
                }
                .prefix(budget)
        )
    }

    /// The eager sweep (#45): creates surfaces in the background for the
    /// active space's tabs with a pending agent restore, staggered, so
    /// switching to one lands on an already-resumed session instead of
    /// watching the resume command get typed. The selected tab is skipped —
    /// the workspace host creates it on first render — and tabs without a
    /// pending restore stay lazy. Runs at launch and again on every space
    /// switch: restarting cancels the previous sweep's unfired ticks, and
    /// tabs it already warmed were consumed, so a re-sweep only picks up
    /// what's still dormant. The full gate chain (including the adapters'
    /// on-disk checks) runs at fire time, not here, so that I/O stays off
    /// the first render.
    func eagerlyRestoreAgentSessions() {
        eagerRestoreTicks.forEach { $0.cancel() }
        eagerRestoreTicks = []
        for (index, session) in eagerRestoreCandidates().enumerated() {
            let sessionID = session.id
            let tick = DispatchWorkItem { [weak self] in
                guard let self else { return }
                // Re-resolved at fire time: the tab may have closed during
                // the stagger (its surface must not come back), gone to
                // sleep (waking it is the user's call), its restore may
                // have evaporated (toggled off or consumed — the tab must
                // stay lazy), and its cwd may have changed. A tab whose
                // surface already exists is skipped rather than "warmed":
                // view(for:) would hand back the live view unchanged, and
                // counting that no-op against the budget spends the whole
                // "recent 5" on tabs that were never asleep.
                guard let live = self.sessions.first(where: { $0.id == sessionID }),
                      !live.isSleeping,
                      GhosttySurfaceManager.shared.existingView(for: sessionID) == nil,
                      AgentSessionStore.shared.hasPendingRestore(forTab: sessionID)
                else { return }
                self.wireSurfaceCallbacks(GhosttySurfaceManager.shared.view(for: live), for: sessionID)
                // A real background wake spends one slot of the launch-wide
                // budget; the guards above ensure no-ops never do.
                self.agentWakesThisLaunch += 1
            }
            eagerRestoreTicks.append(tick)
            DispatchQueue.main.asyncAfter(
                deadline: .now() + Self.eagerRestoreStagger * Double(index + 1),
                execute: tick
            )
        }
    }

    // MARK: - Renaming / status

    /// Inline-rename requests from menu shortcuts; the sidebar page owning
    /// the target picks it up and focuses the row's edit field.
    enum RenameRequest: Equatable {
        case session(TerminalSession.ID)
        case folder(TerminalFolder.ID)
    }

    @Published var renameRequest: RenameRequest?

    /// ⌘R: inline-rename the selected tab in the sidebar.
    func requestRenameOfSelection() {
        guard let selection else { return }
        renameRequest = .session(selection)
    }

    /// ⇧⌘R: inline-rename the selected tab's folder, or the tab when loose.
    func requestRenameOfSelectionContainer() {
        guard let selection else { return }
        renameRequest = selectionFolder.map { .folder($0.id) } ?? .session(selection)
    }


    /// Manual rename; pins the title so shell and auto naming never touch it.
    func rename(_ session: TerminalSession, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        update(session.id) { item in
            item.title = trimmed
            item.titleOrigin = .user
        }
        save()
    }

    /// Live title from shell integration. The display title only lands while
    /// the tab still has its default naming — an auto or user name always
    /// wins — but process detection reads every event regardless, so the
    /// sidebar badge stays live on named tabs too.
    func applyShellTitle(_ sessionID: TerminalSession.ID, title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let display = Self.displayTitle(fromShellTitle: trimmed)
        // Alias-proof detection needs every event, even ones that change
        // nothing here, so schedule it before the no-op bail.
        scheduleForegroundProcessCheck(for: sessionID)
        // Compute first, publish only on change: agents retitle every few
        // seconds, and a repeat event must not touch @Published state or
        // re-encode the state file.
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return }
        // Process detection reads the raw title; only the display collapses.
        let detected = TabProcess.detect(after: session.runningProcess, title: trimmed)
        let displayLands = session.titleOrigin == .shell && session.title != display
        guard detected != session.runningProcess || displayLands else { return }
        update(sessionID) { item in
            item.runningProcess = detected
            guard item.titleOrigin == .shell, item.title != display else { return }
            item.title = display
        }
        save()
    }

    /// Delay before asking the pty what's actually running: long enough for
    /// the command to exec (preexec titles arrive before the shell forks),
    /// short enough that the badge still feels live.
    private static let foregroundCheckDelay: TimeInterval = 0.5

    /// Sessions with a foreground check already queued; coalesces bursts of
    /// title events (agents retitle constantly) into one walk per window.
    private var pendingForegroundChecks: Set<TerminalSession.ID> = []

    /// Title-based detection can't see through shell aliases — preexec
    /// reports the command *as typed*, so `alias c="claude"` never matches
    /// the table. Shortly after each title event, re-run detection on the
    /// pty's actual foreground process, which is alias-proof and also
    /// catches agents launched from scripts.
    private func scheduleForegroundProcessCheck(for sessionID: TerminalSession.ID) {
        guard !pendingForegroundChecks.contains(sessionID) else { return }
        pendingForegroundChecks.insert(sessionID)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.foregroundCheckDelay) { [weak self] in
            guard let self else { return }
            self.pendingForegroundChecks.remove(sessionID)
            // A tab's program is not this app's descendant: the core, not
            // the process table, says what is in its foreground.
            let resolution = EnsoServerEvents.shared.resolution(for: sessionID)
            // Compute first, publish only on change: update() mutates
            // @Published state and re-renders the sidebar and header, so a
            // no-op detection — the steady state for a long-running agent
            // retitling every few seconds — must not touch it.
            guard let session = self.sessions.first(where: { $0.id == sessionID }) else { return }
            let detected = TabProcess.detect(after: session.runningProcess, foreground: resolution)
            guard detected != session.runningProcess else { return }
            self.update(sessionID) { $0.runningProcess = detected }
        }
    }

    /// The core lost this tab's terminal (its holder died). Give the tab a
    /// new one the way a sleep and wake would, without the sleeping state:
    /// note the agent that was running, drop the dead surface, mount a
    /// fresh one, which types the agent's restore into the new shell.
    func rebuildLostTerminal(_ sessionID: TerminalSession.ID) {
        guard let session = sessions.first(where: { $0.id == sessionID }), !session.isSleeping else { return }
        if persistToDisk, !stateFileIsReadOnly {
            let agent = session.runningProcess.flatMap { process in
                AgentSessionAdapterRegistry.all.contains { $0.agentID == process.rawValue } ? process : nil
            }
            AgentSessionStore.shared.recordSleep(forTab: sessionID, agent: agent)
        }
        let fontSize = GhosttySurfaceManager.shared.fontSize(for: sessionID)
        GhosttySurfaceManager.shared.closeSurface(for: sessionID)
        update(sessionID) { $0.runningProcess = nil }
        if let live = sessions.first(where: { $0.id == sessionID }) {
            mountWokenSurface(for: live, fontSize: fontSize)
        }
    }

    /// A tab's folder and foreground program, as the core reports them.
    func applyBoxForeground(
        _ sessionID: TerminalSession.ID,
        workingDirectory: String,
        resolution: ForegroundResolution
    ) {
        updateWorkingDirectory(sessionID, to: workingDirectory)
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return }
        let detected = TabProcess.detect(after: session.runningProcess, foreground: resolution)
        guard detected != session.runningProcess else { return }
        update(sessionID) { $0.runningProcess = detected }
        save()
    }

    /// Shells commonly report the cwd as the title — sometimes pre-shortened
    /// by ghostty to "…/a/b/c" — which makes tab names span the whole path.
    /// Collapse path-like titles to just the deepest folder name.
    private static func displayTitle(fromShellTitle title: String) -> String {
        guard title.hasPrefix("/") || title.hasPrefix("~") || title.hasPrefix("…") else { return title }
        let expanded = (title as NSString).expandingTildeInPath
        guard expanded != NSHomeDirectory(), expanded != "/" else { return "Terminal" }
        let folder = (expanded as NSString).lastPathComponent
        return folder.isEmpty || folder == "…" ? title : folder
    }

    /// One-shot LLM name; lands only on tabs the user hasn't renamed and
    /// that weren't already auto-named. `force` (explicit palette command)
    /// overwrites any name, including a user rename.
    func applyAutoName(_ sessionID: TerminalSession.ID, title: String, force: Bool = false) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        update(sessionID) { item in
            guard force || item.titleOrigin == .shell else { return }
            item.title = trimmed
            item.titleOrigin = .auto
        }
        save()
    }

    func rename(_ folder: TerminalFolder, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        for spaceIndex in spaces.indices {
            if spaces[spaceIndex].modifyFolder(folder.id, { $0.title = trimmed }) {
                break
            }
        }
        save()
    }

    /// Live cwd reported by shell integration (OSC 7 → ghostty PWD action).
    /// Persisted, so a restored session's surface respawns where it left off.
    func updateWorkingDirectory(_ sessionID: TerminalSession.ID, to path: String) {
        guard !path.isEmpty else { return }
        // Shells re-report the cwd on every prompt; only an actual move gets
        // published and persisted.
        guard let session = sessions.first(where: { $0.id == sessionID }),
              session.workingDirectory != path else { return }
        update(sessionID) { item in
            item.workingDirectory = path
        }
        rememberWorkingDirectory(path, forFolderContaining: sessionID)
        save()
    }

    /// Writes the folder's remembered directory on every member cwd change,
    /// so it always tracks the live cwd of the tab that most recently moved —
    /// captured continuously rather than only on tab removal, which would
    /// lose the value if the app quits uncleanly.
    private func rememberWorkingDirectory(_ path: String, forFolderContaining sessionID: TerminalSession.ID) {
        for spaceIndex in spaces.indices {
            var found = false
            spaces[spaceIndex].modifyFolders { folder in
                guard !found, folder.sessions.contains(where: { $0.id == sessionID }) else { return }
                folder.lastWorkingDirectory = path
                found = true
            }
            if found { return }
        }
    }

    /// A remembered directory is only worth spawning into while it still
    /// exists; stale paths fall back to the default instead of failing.
    private static func existingDirectory(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        let expanded = (path as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        return path
    }

    /// Tabs whose agent is in the middle of a turn, as Enso Server reports
    /// it (a terminal's `working` status; see EnsoServerEvents). Live state,
    /// never saved: the server says it again on every launch. Plain
    /// programs report nothing, so they are never in here.
    @Published private(set) var workingSessionIDs: Set<TerminalSession.ID> = []

    /// One tab started or stopped working. Publishes only on a change.
    func setWorking(_ sessionID: TerminalSession.ID, _ isWorking: Bool) {
        guard workingSessionIDs.contains(sessionID) != isWorking else { return }
        if isWorking {
            workingSessionIDs.insert(sessionID)
        } else {
            workingSessionIDs.remove(sessionID)
        }
    }

    /// Every working tab at once, from a full server snapshot.
    func setWorkingSessions(_ sessionIDs: Set<TerminalSession.ID>) {
        guard workingSessionIDs != sessionIDs else { return }
        workingSessionIDs = sessionIDs
    }

    /// Whether anything in the folder, at any depth, is working: what a
    /// closed folder row's activity dots show. `except` leaves out a tab
    /// that is on screen anyway (the one peeking out under the folder).
    func hasWorkingSession(in folder: TerminalFolder, except shown: TerminalSession.ID? = nil) -> Bool {
        guard !workingSessionIDs.isEmpty else { return false }
        return folder.allSessions.contains {
            $0.id != shown && !$0.isSleeping && workingSessionIDs.contains($0.id)
        }
    }

    func markSelectedNeedsAttention() {
        guard let selection else { return }
        update(selection) { item in
            item.status = .attention
            item.lastActivity = .now
        }
    }

    /// The escalation distinction attention policy needs, and nothing more —
    /// the watcher's payload-carrying event type stays out of the store so
    /// the store never grows a dependency on the tailing layer.
    enum AgentAttentionKind {
        /// The agent is blocked on the user (permission prompt, idle input).
        case needsInput
        /// The agent finished a response and went idle.
        case finishedResponding
    }

    /// EnsoApp points this at AgentNotificationCenter so an acknowledged (or
    /// closed) tab's banner leaves Notification Center with the dot. A
    /// callback, not a direct call: every UN* symbol stays out of this store,
    /// which must remain testable without a signed bundle.
    var onAttentionCleared: ((TerminalSession.ID) -> Void)?

    /// An agent in the tab asked for the user (Notification hook) or
    /// finished a response (Stop hook). Marks the tab's row with the
    /// attention dot and returns its title when the caller should also post
    /// a system notification — nil means stay silent: the tab is unknown, or
    /// the user is already looking at it (selected while the app is active).
    /// A repeated finishedResponding while the dot is already lit stays
    /// silent (one notification per attention episode), but needsInput posts
    /// even then: a blocking permission prompt must escalate past an earlier
    /// "finished responding" mark, and the notification request id is the
    /// tab UUID, so the newer banner replaces the older one instead of
    /// stacking. AppKit-free on purpose: the caller passes app activity, and
    /// EnsoApp owns the UserNotifications side, so this stays testable
    /// without a signed bundle.
    func handleAgentAttention(
        tabID: TerminalSession.ID, kind: AgentAttentionKind, isAppActive: Bool
    ) -> String? {
        guard let session = sessions.first(where: { $0.id == tabID }) else { return nil }
        // A sleeping tab has no agent left to need anything. The watcher
        // polls at 1Hz, so a hook line appended in the instant before the
        // sleep lands arrives just after it — and re-lighting the row (plus
        // a "finished responding" banner whose click would wake the tab)
        // takes back the thing the user just did.
        guard !session.isSleeping else { return nil }
        if tabID == selection, isAppActive { return nil }
        let alreadyMarked = session.status == .attention
        update(tabID) { item in
            item.status = .attention
            item.lastActivity = .now
        }
        if kind == .finishedResponding, alreadyMarked { return nil }
        return session.title
    }

    /// App activation acknowledges the selected tab's dot. An event that
    /// marks the SELECTED tab while the app is inactive can never be cleared
    /// by a selection change — selection is already there — so EnsoApp calls
    /// this from its didBecomeActive observer; the store never watches
    /// NSApplication itself (AppKit-free).
    func acknowledgeSelectedAttention() {
        clearAttention(selection)
    }

    /// Selecting a tab acknowledges its attention dot. Guarded like recency
    /// recording: Ctrl-Tab previews pass through tabs the user never chose,
    /// so only the committed pick (via recordSelectionRecency) clears.
    private func clearAttention(_ sessionID: TerminalSession.ID?) {
        guard let sessionID, !isCyclingSelection else { return }
        guard let session = sessions.first(where: { $0.id == sessionID }),
              session.status == .attention else { return }
        // A sleeping tab has no shell to be running: it goes back to the
        // idle state the sleep set, not to .running. Reachable whenever a
        // non-waking selection lands on a sleeping row whose dot is lit.
        update(sessionID) { $0.status = session.isSleeping ? .idle : .running }
        onAttentionCleared?(sessionID)
    }

    // MARK: - Focus navigation (within the active space)

    func focusNextSession() {
        let flattened = activeSpace.sessions
        guard !flattened.isEmpty else { return }
        guard let selection, let index = flattened.firstIndex(where: { $0.id == selection }) else {
            self.selection = flattened.first?.id
            return
        }
        self.selection = flattened[(index + 1) % flattened.count].id
    }

    func focusPreviousSession() {
        let flattened = activeSpace.sessions
        guard !flattened.isEmpty else { return }
        guard let selection, let index = flattened.firstIndex(where: { $0.id == selection }) else {
            self.selection = flattened.first?.id
            return
        }
        let nextIndex = index == 0 ? flattened.count - 1 : index - 1
        self.selection = flattened[nextIndex].id
    }

    func focusSession(atShortcutIndex shortcutIndex: Int) {
        let index = shortcutIndex - 1
        let flattened = activeSpace.sessions
        guard flattened.indices.contains(index) else { return }
        selection = flattened[index].id
    }

    // MARK: - Selection recency

    /// The space's sessions in most-recently-used order; sessions never
    /// selected this launch keep their display order at the end.
    func recencyOrderedSessions(inSpace spaceID: SidebarSpace.ID) -> [TerminalSession] {
        guard let space = spaces.first(where: { $0.id == spaceID }) else { return [] }
        let all = space.sessions
        let order = recency[spaceID] ?? []
        let ranked = order.compactMap { id in all.first { $0.id == id } }
        let rest = all.filter { session in !order.contains(session.id) }
        return ranked + rest
    }

    /// The Ctrl-Tab switcher's stops: recency order with each split
    /// container collapsed to its most recently used member. A split is
    /// ONE tab in the sidebar, so it is ONE stop in the cycle — pane
    /// focus records recency per member, and without the collapse an
    /// actively-used split's panes occupy the top TWO stops and Ctrl-Tab
    /// ping-pongs between siblings instead of reaching other tabs.
    /// Landing on the stop selects the surviving entry: the member
    /// focused most recently inside the container.
    func switcherOrderedSessions(inSpace spaceID: SidebarSpace.ID) -> [TerminalSession] {
        var seenContainers: Set<SplitContainer.ID> = []
        return recencyOrderedSessions(inSpace: spaceID).filter { session in
            guard let container = splitContainer(containing: session.id) else { return true }
            return seenContainers.insert(container.id).inserted
        }
    }

    /// Called by the switcher on commit, after cycling suppressed recording
    /// (and attention clearing — the committed pick is the acknowledgment;
    /// likewise waking, since a preview must not spawn shells).
    func recordSelectionRecency() {
        recordRecency(selection)
        clearAttention(selection)
        wakeIfSleeping(selection)
    }

    /// Every session in recency order across spaces (active space first),
    /// paired with its containing space for display context.
    func recencyOrderedSessionsAcrossSpaces() -> [(session: TerminalSession, space: SidebarSpace)] {
        let orderedSpaces = [activeSpace] + spaces.filter { $0.id != activeSpaceID }
        return orderedSpaces.flatMap { space in
            recencyOrderedSessions(inSpace: space.id).map { ($0, space) }
        }
    }

    /// Selects a session wherever it lives, switching spaces when needed.
    /// One activateSpace call with the selection included, so a cross-space
    /// reveal's sweep is aimed at the revealed tab — not at the space's
    /// remembered selection it would otherwise warm for nothing.
    /// False when no space contains it: a notification click can outlive its
    /// tab, and assigning selection to a ghost id would point the workspace
    /// at nothing.
    @discardableResult
    func reveal(_ sessionID: TerminalSession.ID) -> Bool {
        guard let space = spaces.first(where: { $0.sessions.contains { $0.id == sessionID } })
        else { return false }
        if let folder = space.folder(containing: sessionID) { expandFolderPath(to: folder.id) }
        activateSpace(space.id, selecting: sessionID)
        // A reveal is a genuine pick (palette row, notification click):
        // activateSpace lands the selection non-waking, so a sleeping
        // target wakes here, exactly like clicking its sidebar row.
        wakeIfSleeping(sessionID)
        return true
    }

    private func recordRecency(_ sessionID: TerminalSession.ID?) {
        guard let sessionID, !isCyclingSelection else { return }
        var order = recency[activeSpaceID] ?? []
        order.removeAll { $0 == sessionID }
        order.insert(sessionID, at: 0)
        recency[activeSpaceID] = order
    }

    private func touch(_ sessionID: TerminalSession.ID?) {
        guard let sessionID else { return }
        update(sessionID) { item in
            item.lastActivity = .now
        }
    }

    // MARK: - Mutation helpers

    private func withSpace(_ id: SidebarSpace.ID, _ mutate: (inout SidebarSpace) -> Void) {
        guard let index = spaces.firstIndex(where: { $0.id == id }) else { return }
        mutate(&spaces[index])
    }

    private func update(_ id: TerminalSession.ID, mutate: (inout TerminalSession) -> Void) {
        for spaceIndex in spaces.indices {
            if Self.updateSession(id, in: &spaces[spaceIndex].pinnedItems, mutate: mutate) {
                return
            }
        }
    }

    /// Mutates one session in place wherever it nests in the item tree;
    /// returns whether it was found.
    private static func updateSession(
        _ id: TerminalSession.ID,
        in items: inout [SidebarPinnedItem],
        mutate: (inout TerminalSession) -> Void
    ) -> Bool {
        for index in items.indices {
            switch items[index] {
            case .tab(var session) where session.id == id:
                mutate(&session)
                items[index] = .tab(session)
                return true
            case .folder(var folder):
                if updateSession(id, in: &folder.items, mutate: mutate) {
                    items[index] = .folder(folder)
                    return true
                }
            default:
                break
            }
        }
        return false
    }

    // MARK: - Persistence

    /// Schema version this build writes and understands. Version 1 is the
    /// shape below — `spaces`, each carrying its own folders, tabs, pin
    /// state and lastSelection, plus a flat `splitContainers` list — and
    /// covers every file written before versioning shipped, since those
    /// carry no `version` key at all. Bump this only for a change the
    /// decoder above cannot absorb with an optional property; that is
    /// what the migration hook is for.
    ///
    /// Version 2 adds archived folders. The decoder absorbs those, but an
    /// older build would drop them, tabs and all, on its first save, so the
    /// number makes it open the file read-only instead. Files are only
    /// stamped 2 while something is archived (see `save`): without that,
    /// going back to an older build stays harmless.
    static let stateSchemaVersion = 2

    /// Internal rather than private so the schema handling can be tested
    /// without a real state file on disk.
    struct PersistedState: Codable {
        /// Absent in every file written before versioning shipped; see
        /// `stateSchemaVersion`.
        var version: Int?
        var spaces: [SidebarSpace]
        /// Absent in state files written before splits shipped.
        var splitContainers: [SplitContainer]?
        /// Absent in state files written before folder collapse persisted.
        var collapsedFolderIDs: [TerminalFolder.ID]?

        /// An unversioned file is version 1 by definition.
        var schemaVersion: Int { version ?? 1 }

        /// Written by a build that knows something this one doesn't.
        var isFutureSchema: Bool { schemaVersion > TerminalSessionStore.stateSchemaVersion }
    }

    /// Pre-spaces state file layout, migrated on first load.
    private struct LegacyPersistedState: Codable {
        var pinnedFolders: [TerminalFolder]
        var pinnedSessions: [TerminalSession]
        var ephemeralSessions: [TerminalSession]
    }

    private static let stateURL: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        // Per-build-identity folder (debug builds get "Enso Dev", the Next
        // channel gets "Enso Next") so a dev or Next build running alongside
        // the installed Enso can't clobber its state.json — two live writers
        // is last-writer-wins data loss.
        let base = EnsoAppSupport.directory

        // One-time migration from a prior app identity, most recent first:
        // "Bloom" was the name before the Enso rename; "cmux-alternative"
        // was the identity before that. The app support folder is keyed on
        // this literal name, not the bundle id, so the rename would otherwise
        // orphan a user's saved sessions.
        if !FileManager.default.fileExists(atPath: base.path) {
            for legacyName in ["Bloom", "cmux-alternative"] {
                let legacy = appSupport.appendingPathComponent(legacyName, isDirectory: true)
                if FileManager.default.fileExists(atPath: legacy.path) {
                    try? FileManager.default.moveItem(at: legacy, to: base)
                    break
                }
            }
        }

        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("state.json")
    }()

    private static func loadState() -> PersistedState? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return decodeState(from: data)
    }

    /// Just the version, for a file whose body this build can't decode.
    private struct StateVersionProbe: Codable {
        var version: Int?
    }

    /// Split out of `loadState()` so both the legacy migration and the
    /// version handling are testable without touching the real file.
    static func decodeState(from data: Data) -> PersistedState? {
        if let state = try? JSONDecoder().decode(PersistedState.self, from: data) {
            return state
        }
        if let legacy = try? JSONDecoder().decode(LegacyPersistedState.self, from: data) {
            return PersistedState(spaces: [
                SidebarSpace(
                    name: "Main",
                    pinnedFolders: legacy.pinnedFolders,
                    pinnedSessions: legacy.pinnedSessions,
                    tabs: legacy.ephemeralSessions
                )
            ])
        }
        // Last resort: a newer build's file whose body this decoder can't
        // read at all. Recovering the version alone is still worth it —
        // the caller reads that as "hands off" and runs the launch
        // read-only, so a downgrade leaves the file intact instead of
        // replacing a user's spaces with a fresh default one.
        if let probe = try? JSONDecoder().decode(StateVersionProbe.self, from: data),
           let version = probe.version, version > stateSchemaVersion {
            return PersistedState(version: version, spaces: [])
        }
        return nil
    }

    static func schemaVersion(for spaces: [SidebarSpace]) -> Int {
        spaces.contains { !$0.archivedFolders.isEmpty } ? stateSchemaVersion : 1
    }

    private func save() {
        guard persistToDisk, !stateFileIsReadOnly else { return }
        withSpace(activeSpaceID) { $0.lastSelection = selection }
        guard let data = try? JSONEncoder().encode(
            PersistedState(
                version: Self.schemaVersion(for: spaces), spaces: spaces, splitContainers: splitContainers,
                // Sorted so re-saves don't shuffle the file.
                collapsedFolderIDs: collapsedFolderIDs.sorted { $0.uuidString < $1.uuidString }
            )
        ) else { return }
        try? data.write(to: Self.stateURL, options: .atomic)
    }
}

extension TerminalSessionStore {
    static var preview: TerminalSessionStore {
        TerminalSessionStore(
            spaces: [
                SidebarSpace(
                    name: "Work",
                    icon: .symbol("hammer.fill"),
                    pinnedFolders: [
                        TerminalFolder(
                            title: "enso",
                            sessions: [
                                TerminalSession(title: "main", workingDirectory: "~", accent: .blue),
                                TerminalSession(title: "agent", workingDirectory: "~", accent: .green)
                            ]
                        )
                    ],
                    pinnedSessions: [
                        TerminalSession(title: "scratch", workingDirectory: "~", accent: .orange)
                    ],
                    tabs: [
                        TerminalSession(title: "Terminal", workingDirectory: "~", accent: .pink)
                    ]
                ),
                SidebarSpace(
                    name: "Play",
                    icon: .emoji("🎮"),
                    tabs: [
                        TerminalSession(title: "games", workingDirectory: "~", accent: .violet)
                    ]
                )
            ],
            persistToDisk: false
        )
    }
}
