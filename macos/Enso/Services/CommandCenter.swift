import AppKit
import Combine
import SwiftUI

/// The ⌘T/⌘P command center: one fuzzy palette over tabs, spaces, and
/// commands, grouped into "Recent Tabs", "Spaces", and "Commands" sections.
/// The empty sheet preselects the top recent tab (Enter jumps back to it) and
/// offers a short command menu; typing filters across everything at once, each
/// section sorted by score. The first nine rows keep ⌘1–9 quick-select.
@MainActor
final class CommandCenter: ObservableObject {
    static let shared = CommandCenter()

    /// Search is the palette; the rename modes turn the search field into
    /// an argument input ("new name") without leaving the palette.
    enum Mode {
        case search
        case renameTab(TerminalSession.ID)
        case renameSpace(SidebarSpace.ID)
    }

    @Published private(set) var isOpen = false
    @Published private(set) var mode: Mode = .search
    @Published var query = "" {
        didSet { rebuild() }
    }
    @Published private(set) var items: [PaletteItem] = []
    @Published var highlightedIndex = 0
    /// Non-nil while a command's option sheet is up (e.g. "Change
    /// Appearance"): the palette shows only these items, filtered by the
    /// query, and Esc backs out to the main sheet instead of closing.
    private var submenuItems: [PaletteItem]?

    var isRenaming: Bool {
        if case .search = mode { return false }
        return true
    }

    /// Test hook: whether the local key monitor is currently installed.
    var isMonitorInstalled: Bool { monitor != nil }

    var inputPlaceholder: String {
        switch mode {
        case .search: "Search tabs, commands or processes"
        case .renameTab: "New tab name…"
        case .renameSpace: "New space name…"
        }
    }

    private weak var store: TerminalSessionStore?
    /// Injected by CommandCenterView: opening the custom settings Window
    /// scene needs SwiftUI's environment openWindow action.
    var openWindow: OpenWindowAction?
    // Freed from deinit, which is nonisolated under strict concurrency.
    nonisolated(unsafe) private var monitor: Any?
    /// KeyDowns we swallowed whose keyUp hasn't arrived yet. The monitor
    /// outlives close() until this drains — otherwise the release lands on
    /// the refocused terminal and kitty-protocol TUIs act on it.
    private var swallowedKeyCodes = Set<UInt16>()

    private init() {}

    func attach(to store: TerminalSessionStore) {
        self.store = store
    }

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    func toggle() {
        isOpen ? close() : open()
    }

    func open() {
        guard store != nil, !isOpen else { return }
        AddFolderCenter.shared.close(restoringFocus: false)
        mode = .search
        submenuItems = nil
        query = ""
        highlightedIndex = 0
        rebuild()
        isOpen = true

        // The previous close's monitor may still be draining swallowed
        // keyUps; reuse it. Installing a second would orphan the first,
        // and orphaned monitors turn every Enter into "New Terminal".
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                self?.handleKey(event) ?? event
            }
        }
    }

    /// ⇧⌘P: opens straight into the ">" command filter.
    func openCommandMode() {
        if !isOpen {
            open()
        }
        query = "> "
        // Focusing the field selects its contents (so typing would erase
        // the prefix); park the cursor at the end once focus settles.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            guard let editor = NSApp.keyWindow?.fieldEditor(false, for: nil) as? NSTextView else { return }
            editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0)
        }
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        mode = .search
        removeMonitorWhenDrained()
        // Hand the keyboard back to the visible terminal — but resolve
        // which terminal a turn later, not now. execute() closes the
        // palette first and runs the command after, and commands that
        // create or reveal a tab move the selection: an eager read aims
        // the restore at the old tab, whose surface may already be
        // detached from the window when the attempt fires (issue #21).
        // The extra turn also lets SwiftUI finish tearing down the
        // palette's focused search field, which clears first responder
        // as it unwinds and would wipe an immediate grab — the same race
        // the open path defers around when it focuses the field.
        let store = store
        DispatchQueue.main.async {
            GhosttySurfaceManager.shared.restoreFocus(to: store?.selection)
        }
    }

    func execute(_ index: Int) {
        guard items.indices.contains(index) else { return }
        let item = items[index]
        if item.keepsOpen {
            item.perform()
        } else {
            close()
            item.perform()
        }
    }

    // MARK: - Rename modes

    private func beginRename() {
        guard let store, let session = store.selectedSession else {
            close()
            return
        }
        mode = .renameTab(session.id)
        query = session.title
    }

    private func beginSpaceRename() {
        guard let store else {
            close()
            return
        }
        let space = store.activeSpace
        mode = .renameSpace(space.id)
        query = space.name
    }

    private func commitRename() {
        let name = query.trimmingCharacters(in: .whitespacesAndNewlines)
        switch mode {
        case .renameTab(let sessionID):
            if let store, let session = store.sessions.first(where: { $0.id == sessionID }), !name.isEmpty {
                store.rename(session, to: name)
            }
        case .renameSpace(let spaceID):
            store?.renameSpace(spaceID, to: name)
        case .search:
            break
        }
        close()
    }

    private func cancelRename() {
        mode = .search
        query = ""
    }

    /// Esc from either path: the key monitor, or AppKit's cancelOperation
    /// when the event reaches the responder chain anyway. In full screen
    /// an unconsumed Esc falls through to NSWindow, whose default
    /// cancelOperation exits full screen (issue #61) — so the palette
    /// must answer it at both layers.
    func escapePressed() {
        if isRenaming {
            cancelRename()
        } else if submenuItems != nil {
            submenuItems = nil
            query = ""
        } else {
            close()
        }
    }

    // MARK: - Keyboard

    func handleKey(_ event: NSEvent) -> NSEvent? {
        if event.type == .keyUp {
            guard swallowedKeyCodes.remove(event.keyCode) != nil else { return event }
            removeMonitorWhenDrained()
            return nil
        }
        // Closed palette: the monitor only lingers to drain swallowed
        // keyUps; keyDowns belong to the terminal.
        guard isOpen else { return event }
        // Registered before the action runs: Enter/Esc close() the palette
        // mid-handling, and close's drain check must count this key as
        // pending or it tears the monitor down before the keyUp arrives.
        swallowedKeyCodes.insert(event.keyCode)
        let result = handleKeyDown(event)
        if result != nil {
            swallowedKeyCodes.remove(event.keyCode)
            removeMonitorWhenDrained()
        }
        return result
    }

    /// Drops the monitor once the palette is closed and every swallowed
    /// key has been released.
    private func removeMonitorWhenDrained() {
        guard !isOpen, swallowedKeyCodes.isEmpty, let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
    }

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        if isRenaming {
            switch event.keyCode {
            case 53: // esc backs out to the search sheet
                escapePressed()
                return nil
            case 36, 76: // return / keypad enter
                commitRename()
                return nil
            default:
                return event
            }
        }

        switch event.keyCode {
        case 53: // esc backs out of a submenu first, then closes
            escapePressed()
            return nil
        case 125: // down
            moveHighlight(1)
            return nil
        case 126: // up
            moveHighlight(-1)
            return nil
        case 36, 76: // return / keypad enter
            execute(highlightedIndex)
            return nil
        default:
            break
        }

        // ⌘1–9 executes the corresponding visible row directly.
        if event.modifierFlags.contains(.command),
           let digit = event.charactersIgnoringModifiers.flatMap({ Int($0) }),
           (1...9).contains(digit) {
            execute(digit - 1)
            return nil
        }

        return event
    }

    private func moveHighlight(_ delta: Int) {
        guard !items.isEmpty else { return }
        highlightedIndex = (highlightedIndex + delta + items.count) % items.count
    }

    // MARK: - Results

    private func rebuild() {
        // Rename mode: the query is the new tab name, not a search.
        guard case .search = mode else { return }
        guard let store else {
            items = []
            return
        }

        // Submenu mode: only the submenu's options, filtered.
        if let submenuItems {
            let trimmed = query.trimmingCharacters(in: .whitespaces)
            items = trimmed.isEmpty ? submenuItems : Self.filter(submenuItems, query: trimmed)
            highlightedIndex = 0
            return
        }

        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix(">") {
            // VS Code-style command filter: "> " shows commands only.
            let commandQuery = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
            let commands = commandItems(in: store)
            items = commandQuery.isEmpty ? commands : Self.filter(commands, query: commandQuery)
        } else if trimmed.isEmpty {
            // Default sheet: "Suggestions" up top with the new-tab actions
            // (Enter opens a fresh tab, as before the redesign), four recent
            // tabs from the current space, then a short "Commands" menu,
            // with other spaces below the fold.
            items = newTabItems(in: store, section: .suggestions)
                + Array(recentTabItems(in: store).prefix(4))
                + menuCommandItems(in: store)
                + extraSpaceItems(in: store)
        } else {
            // Filtered results stay grouped by kind so section headers read
            // cleanly: tabs, then spaces, then commands — each sorted by score.
            items = Self.filter(tabItems(in: store), query: trimmed)
                + Self.filter(spaceItems(in: store), query: trimmed)
                + Self.filter(commandItems(in: store), query: trimmed)
        }
        highlightedIndex = 0
    }

    /// Fuzzy-filters items by title (and any hidden search aliases,
    /// keeping the best score) and sorts the survivors by score.
    private static func filter(_ candidates: [PaletteItem], query: String) -> [PaletteItem] {
        candidates
            .compactMap { item -> (PaletteItem, Int)? in
                let score = ([item.title] + item.searchAliases)
                    .compactMap { fuzzyScore(query: query, in: $0) }
                    .max()
                guard let score else { return nil }
                return (item, score)
            }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
    }

    /// Every tab across all spaces, recency-ordered — the search corpus.
    private func tabItems(in store: TerminalSessionStore) -> [PaletteItem] {
        store.recencyOrderedSessionsAcrossSpaces().map { session, space in
            tabItem(for: session, in: space, store: store)
        }
    }

    /// The default sheet's "Recent Tabs": current space only.
    private func recentTabItems(in store: TerminalSessionStore) -> [PaletteItem] {
        let space = store.activeSpace
        return store.recencyOrderedSessions(inSpace: space.id).map { session in
            tabItem(for: session, in: space, store: store)
        }
    }

    private func tabItem(
        for session: TerminalSession,
        in space: SidebarSpace,
        store: TerminalSessionStore
    ) -> PaletteItem {
        let folder = Self.folder(of: session.id, in: space)
        // Resolved at build time, like the title: a sleeping tab shows the
        // moon, a tab running a detected process its badge, an idle one the
        // terminal glyph — the same pairing the sidebar rows use. Sleeping
        // rows trade the folder context for the tab's directory: parked
        // tabs all look alike, and the cwd is what tells them apart.
        let icon: PaletteItem.Icon = if session.isSleeping {
            .sleeping
        } else if let process = session.runningProcess {
            .process(process)
        } else {
            .idleTerminal
        }
        return PaletteItem(
            id: "tab-\(session.id)",
            icon: icon,
            title: session.title,
            context: session.isSleeping ? session.displayWorkingDirectory : folder?.title,
            contextSymbol: (folder == nil || session.isSleeping) ? nil : "folder",
            verb: "Switch",
            section: .recentTabs,
            kindLabel: "Tab"
        ) { [weak store] in
            store?.reveal(session.id)
        }
    }

    /// The sidebar folder a tab lives in, if any.
    private static func folder(of sessionID: TerminalSession.ID, in space: SidebarSpace) -> TerminalFolder? {
        space.folder(containing: sessionID)
    }

    private func spaceItems(in store: TerminalSessionStore) -> [PaletteItem] {
        store.spaces.map { space in
            PaletteItem(
                id: "space-\(space.id)",
                icon: .space(space.icon),
                title: space.name,
                context: nil,
                verb: "Go",
                section: .spaces,
                kindLabel: "Space"
            ) { [weak store] in
                store?.activateSpace(space.id)
            }
        }
    }

    /// Spaces other than the active one — the only ones worth switching to
    /// from the default sheet. Collapses the "Spaces" section when there is
    /// nowhere else to go.
    private func extraSpaceItems(in store: TerminalSessionStore) -> [PaletteItem] {
        spaceItems(in: store).filter { $0.id != "space-\(store.activeSpaceID)" }
    }

    private func newTabItems(
        in store: TerminalSessionStore,
        section: PaletteItem.Section = .commands
    ) -> [PaletteItem] {
        var items: [PaletteItem] = []
        let folder = store.selection.flatMap { Self.folder(of: $0, in: store.activeSpace) }
        if let folder {
            // The selected tab lives in a sidebar folder: new siblings go
            // into that folder. First on the empty sheet (#28) — ⌘T ↵ is
            // "another terminal for this project" — and named for the
            // folder so the destination reads without thinking.
            items.append(PaletteItem(
                id: "cmd-new-tab-folder",
                icon: .line("LineFolderTab16"),
                title: "New Tab in \(folder.title)",
                context: nil,
                verb: "Open",
                section: section
            ) { [weak store] in
                store?.createSession(inFolder: folder.id)
            })
        }
        // Plain "New Tab": the top entry for loose tabs; behind the folder
        // entry it's the deliberate top-level escape hatch.
        items.append(PaletteItem(
            id: "cmd-new-tab",
            icon: .line("TerminalPlus16"),
            title: "New Tab",
            context: folder == nil ? nil : "Top Level",
            verb: "Open",
            section: section
        ) { [weak store] in
            store?.createSession(workingDirectory: NSHomeDirectory())
        })
        if folder == nil, let current = store.selectedSession {
            // Loose tab: "folder" means the working directory instead.
            let cwd = current.workingDirectory
            items.append(PaletteItem(
                id: "cmd-new-tab-cwd",
                icon: .line("LineFolderTab16"),
                title: "New Tab in Current Folder",
                context: Self.folderName(for: cwd),
                verb: "Open",
                section: section
            ) { [weak store] in
                store?.createSession(besideSelectionWithWorkingDirectory: cwd)
            })
        }
        return items
    }

    /// The short "Commands" menu shown under the recent tabs on the empty
    /// sheet — the handful the mock surfaces, not the full command list
    /// (that appears once you start typing).
    /// "Change Appearance" option sheet: System / Light / Dark, with the
    /// active choice marked. Selecting one applies and closes.
    private func openAppearanceMenu() {
        let current = AppAppearance.current
        func option(_ value: AppAppearance, _ title: String, _ icon: String) -> PaletteItem {
            PaletteItem(
                id: "appearance-\(value.rawValue)",
                icon: .symbol(icon),
                title: title,
                context: current == value ? "Current" : nil,
                verb: "Apply",
                section: .appearance
            ) {
                AppAppearance.set(value)
            }
        }
        submenuItems = [
            option(.system, "System", "circle.lefthalf.filled"),
            option(.light, "Light", "sun.max"),
            option(.dark, "Dark", "moon"),
        ]
        highlightedIndex = 0
        query = ""
    }

    private func menuCommandItems(in store: TerminalSessionStore) -> [PaletteItem] {
        // New-tab items live in the "Suggestions" section up top on the
        // default sheet, so the menu carries only the rest.
        var items: [PaletteItem] = []
        if store.selection != nil {
            items.append(autoRenameTabItem(in: store))
        }
        items.append(settingsItem())
        return items
    }

    private func autoRenameTabItem(in store: TerminalSessionStore) -> PaletteItem {
        PaletteItem(
            id: "cmd-auto-rename-tab",
            icon: .line("LineAutoRename16"),
            title: "Auto Rename Tab",
            context: nil,
            verb: "Run"
        ) { [weak store] in
            guard let store, let selection = store.selection else { return }
            TabAutoNamer.shared.forceName(selection)
        }
    }

    private func settingsItem() -> PaletteItem {
        PaletteItem(
            id: "cmd-settings",
            icon: .line("LineSettings16"),
            title: "Settings",
            context: nil,
            verb: "Run"
        ) { [weak self] in
            self?.openWindow?(id: SettingsPanel.windowID)
        }
    }

    /// The full path never fits the narrow context column, so show just the
    /// deepest folder name.
    private static func folderName(for path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded != NSHomeDirectory(), expanded != "/" else { return "~" }
        return (expanded as NSString).lastPathComponent
    }

    private func commandItems(in store: TerminalSessionStore) -> [PaletteItem] {
        var commands = newTabItems(in: store)

        commands.append(PaletteItem(
            id: "cmd-new-folder",
            icon: .line("FolderPlus16"),
            title: "New Folder",
            context: nil,
            verb: "Run"
        ) { [weak store] in
            // Its name is typed in the sidebar next: after close() has given
            // the terminal the keyboard back, not before.
            AddFolderCenter.afterFocusSettles { store?.createFolder() }
        })

        commands.append(PaletteItem(
            id: "cmd-new-space",
            icon: .line("LineNewSpace16"),
            title: "New Space",
            context: nil,
            verb: "Run"
        ) { [weak store] in
            store?.createSpace(name: "", icon: .dot)
        })

        commands.append(PaletteItem(
            id: "cmd-check-updates",
            icon: .line("LineUpdates16"),
            title: "Check for Updates",
            context: nil,
            verb: "Run"
        ) { [weak store] in
            // All update feedback lives in the sidebar card; surface it.
            store?.isSidebarVisible = true
            UpdateController.shared.checkForUpdates()
        })

        // On-demand changelog: reopens the What's New sheet with the
        // running version's notes. Hidden when the build carries none
        // (installs predating the bundled-notes pipeline).
        if UpdateController.shared.currentVersionNotes != nil {
            commands.append(PaletteItem(
                id: "cmd-whats-new",
                icon: .line("LineNews16"),
                title: "What's New",
                context: "Version \(UpdateController.shared.currentVersion)",
                verb: "Open",
                searchAliases: ["Changelog", "Release Notes"]
            ) {
                UpdateController.shared.showChangelog()
            })
        }

        commands.append(PaletteItem(
            id: "cmd-toggle-appearance",
            icon: .line("LineTheme16"),
            title: "Toggle Light/Dark Mode",
            context: nil,
            verb: "Run"
        ) {
            AppAppearance.toggle()
        })

        commands.append(PaletteItem(
            id: "cmd-change-appearance",
            icon: .line("LineAppearance16"),
            title: "Change Appearance",
            context: nil,
            verb: "Open",
            keepsOpen: true
        ) { [weak self] in
            self?.openAppearanceMenu()
        })

        if store.selection != nil {
            commands.append(PaletteItem(
                id: "cmd-rename-tab",
                icon: .line("LineRename16"),
                title: "Rename Tab",
                context: nil,
                verb: "Rename",
                keepsOpen: true
            ) { [weak self] in
                self?.beginRename()
            })

            commands.append(autoRenameTabItem(in: store))

            commands.append(PaletteItem(
                id: "cmd-split-right",
                icon: .line("LineSplitRight16"),
                title: "Split Right",
                context: "⌘D",
                verb: "Split",
                searchAliases: ["Split Horizontally", "Split Pane", "Vertical Split"]
            ) { [weak store] in
                store?.splitSelection(direction: .horizontal)
            })

            commands.append(PaletteItem(
                id: "cmd-split-down",
                icon: .line("LineSplitDown16"),
                title: "Split Down",
                context: "⇧⌘D",
                verb: "Split",
                searchAliases: ["Split Vertically", "Split Pane", "Horizontal Split"]
            ) { [weak store] in
                store?.splitSelection(direction: .vertical)
            })

            commands.append(PaletteItem(
                id: "cmd-duplicate-tab",
                icon: .line("LineDuplicate16"),
                title: "Duplicate Tab",
                context: nil,
                verb: "Open"
            ) { [weak store] in
                guard let store, let session = store.selectedSession else { return }
                store.createSession(workingDirectory: session.workingDirectory)
            })

            // The two-step exit, mirrored: for a pinned awake tab this
            // slot IS the sleep command (searching "close" still finds it
            // via the alias); sleeping and unpinned tabs keep the real
            // Close. The ⌘W caption rides with the Close title ONLY —
            // ⌘W closes outright, so printing it beside a sleep-titled
            // row would teach the destructive key as the safe one.
            let sleepsOnClose = store.selectedTabSleepsInsteadOfClosing
            commands.append(PaletteItem(
                id: "cmd-close-tab",
                icon: .line(sleepsOnClose ? "LineSleep16" : "LineClose16"),
                title: sleepsOnClose ? "Put Tab to Sleep" : "Close Tab",
                context: sleepsOnClose ? nil : "⌘W",
                verb: "Run",
                searchAliases: sleepsOnClose ? ["Close Tab", "Sleep Tab"] : []
            ) { [weak store] in
                guard let store, let selection = store.selection else { return }
                if store.selectedTabSleepsInsteadOfClosing {
                    guard SleepConfirmation.consentsToSleep(store, sessionIDs: [selection]) else { return }
                } else {
                    guard CloseConfirmation.consentsToClose(store, sessionIDs: [selection]) else { return }
                }
                store.closeSelectedSession()
            })

            // Wake sits beside the close slot whenever the selected tab
            // sleeps, so the keyboard-only path back is one palette away.
            if store.selectedSession?.isSleeping == true {
                commands.append(PaletteItem(
                    id: "cmd-wake-tab",
                    icon: .line("LineWake16"),
                    title: "Wake Tab",
                    context: nil,
                    verb: "Run",
                    searchAliases: ["Resume Tab"]
                ) { [weak store] in
                    guard let store, let selection = store.selection else { return }
                    store.wake(sessionID: selection)
                })
            }

            commands.append(PaletteItem(
                id: "cmd-close-other-tabs",
                icon: .line("LineCloseOtherTabs16"),
                title: "Close Other Tabs",
                context: nil,
                verb: "Run"
            ) { [weak store] in
                guard let store, let selection = store.selection else { return }
                let others = store.activeSpace.sessions.map(\.id).filter { $0 != selection }
                guard !others.isEmpty else { return }
                guard CloseConfirmation.consentsToClose(store, sessionIDs: Set(others)) else { return }
                store.close(sessionIDs: Set(others))
            })

            commands.append(PaletteItem(
                id: "cmd-copy-cwd",
                icon: .line("LineCopy16"),
                title: "Copy Working Directory",
                context: nil,
                verb: "Copy"
            ) { [weak store] in
                guard let session = store?.selectedSession else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(session.workingDirectory, forType: .string)
            })

            commands.append(PaletteItem(
                id: "cmd-open-in-finder",
                icon: .line("LineFinder16"),
                title: "Open in Finder",
                context: nil,
                verb: "Open"
            ) { [weak store] in
                guard let session = store?.selectedSession else { return }
                NSWorkspace.shared.open(URL(fileURLWithPath: session.workingDirectory, isDirectory: true))
            })

            for space in store.spaces where space.id != store.activeSpaceID {
                commands.append(PaletteItem(
                    id: "cmd-move-\(space.id)",
                    icon: .space(space.icon),
                    title: "Move Tab to \(space.name)",
                    context: nil,
                    verb: "Run"
                ) { [weak store] in
                    guard let store, let selection = store.selection else { return }
                    store.moveToEnd([selection], ofSpace: space.id)
                    store.reveal(selection)
                })
            }
        }

        commands.append(PaletteItem(
            id: "cmd-rename-space",
            icon: .line("LineRename16"),
            title: "Rename Space",
            context: nil,
            verb: "Rename",
            keepsOpen: true
        ) { [weak self] in
            self?.beginSpaceRename()
        })

        commands.append(PaletteItem(
            id: "cmd-toggle-sidebar",
            icon: .line("SidebarLine16"),
            title: store.isSidebarVisible ? "Hide Sidebar" : "Show Sidebar",
            context: nil,
            verb: "Run"
        ) { [weak store] in
            store?.isSidebarVisible.toggle()
        })

        #if ENSO_DEVTOOLS
        if PerfBarController.shared.isEnabled {
            commands.append(PaletteItem(
                id: "cmd-toggle-perf-bar",
                icon: .symbol("gauge.with.dots.needle.33percent"),
                title: PerfBarController.shared.toggleTitle,
                context: "⇧⌥⌘P",
                verb: "Run",
                searchAliases: ["Performance", "Perf Bar", "Diagnostics"]
            ) {
                PerfBarController.shared.toggleVisibility()
            })
            commands.append(PaletteItem(
                id: "cmd-space-switch-test-paced",
                icon: .symbol("stopwatch"),
                title: "Run Space Switch Test (Paced)",
                context: nil,
                verb: "Run",
                searchAliases: ["Performance", "Benchmark"]
            ) {
                SpaceSwitchTest.shared.startFromPalette(.paced)
            })
            commands.append(PaletteItem(
                id: "cmd-space-switch-test-burst",
                icon: .symbol("stopwatch"),
                title: "Run Space Switch Test (Burst)",
                context: nil,
                verb: "Run",
                searchAliases: ["Performance", "Benchmark"]
            ) {
                SpaceSwitchTest.shared.startFromPalette(.burst)
            })
        }
        #endif

        commands.append(settingsItem())

        return commands
    }

    /// Case-insensitive subsequence match with bonuses for prefix, word
    /// starts, and consecutive runs. Returns nil when the query doesn't match.
    static func fuzzyScore(query: String, in candidate: String) -> Int? {
        let query = Array(query.lowercased())
        let candidate = Array(candidate.lowercased())
        guard !query.isEmpty else { return 0 }

        var score = 0
        var queryIndex = 0
        var lastMatch = -1

        for (index, char) in candidate.enumerated() where queryIndex < query.count {
            guard char == query[queryIndex] else { continue }
            if index == 0 {
                score += 5
            } else if candidate[index - 1] == " " || candidate[index - 1] == "-" {
                score += 3
            }
            if lastMatch == index - 1 {
                score += 2
            }
            score += 1
            lastMatch = index
            queryIndex += 1
        }

        return queryIndex == query.count ? score : nil
    }
}

struct PaletteItem: Identifiable {
    enum Icon {
        case space(SidebarSpace.Icon)
        case symbol(String)
        /// One of the sidebar's 16pt line icons, by asset name.
        case line(String)
        /// Detected foreground process on a tab row; renders its badge in
        /// the icon slot.
        case process(TabProcess)
        /// Idle tab: the terminal glyph, tinted like the row's other marks.
        case idleTerminal
        /// Sleeping tab: the moon, matching the sidebar's sleep indicator.
        case sleeping
    }

    /// Drives the grouped section headers in the palette.
    enum Section: String {
        case suggestions = "Suggestions"
        case appearance = "Change Appearance To"
        case recentTabs = "Recent Tabs"
        case spaces = "Spaces"
        case commands = "Commands"
    }

    let id: String
    let icon: Icon
    let title: String
    let context: String?
    /// Small SF Symbol shown before the trailing context text (e.g. a
    /// folder glyph next to a folder name).
    var contextSymbol: String? = nil
    let verb: String
    /// Which grouped section this row falls under.
    var section: Section = .commands
    /// A dimmed suffix after the title naming the result kind ("Tab"),
    /// shown when a bare title is ambiguous among mixed results.
    var kindLabel: String? = nil
    /// Hidden synonyms the fuzzy filter also scores, so searches like
    /// "changelog" land on a command titled "What's New". Never displayed.
    var searchAliases: [String] = []
    /// Items that transition the palette (rename mode) instead of acting.
    var keepsOpen: Bool = false
    let perform: () -> Void
}

// MARK: - View

struct CommandCenterView: View {
    @ObservedObject var center: CommandCenter
    @FocusState private var searchFocused: Bool
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var colorScheme

    private var secondaryFont: Font {
        PaletteFont.secondary(Font.Weight.regular.bumped(for: colorScheme))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(center.isRenaming ? "LineRename16" : "LineSearch16")
                    .renderingMode(.template)
                    .foregroundStyle(Theme.text(0.4))

                TextField(center.inputPlaceholder, text: $center.query)
                    .textFieldStyle(.plain)
                    .font(PaletteFont.input(Font.Weight.regular.bumped(for: colorScheme)))
                    .foregroundStyle(Theme.text(0.92))
                    .focused($searchFocused)
                    // Backstop for Esc events the key monitor doesn't
                    // consume: catches cancelOperation here so it never
                    // reaches NSWindow, which in full screen would exit
                    // full screen instead of just closing the palette.
                    .onExitCommand { center.escapePressed() }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 15)

            Rectangle()
                .fill(Theme.ink.opacity(0.06))
                .frame(height: 1)

            if center.isRenaming {
                HStack(spacing: 6) {
                    Text("↵ Rename")
                    Text("·")
                        .foregroundStyle(Theme.text(0.2))
                    Text("esc Cancel")
                }
                .font(secondaryFont)
                .foregroundStyle(Theme.text(0.4))
                .padding(.vertical, 10)
            } else if center.items.isEmpty {
                Text("No matches")
                    .font(secondaryFont)
                    .tracking(PaletteFont.tracking)
                    .foregroundStyle(Theme.text(0.35))
                    .padding(.vertical, 16)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(center.items.enumerated()), id: \.element.id) { index, item in
                                if index == 0 || center.items[index - 1].section != item.section {
                                    sectionHeader(item.section.rawValue, isFirst: index == 0)
                                }
                                row(item, at: index)
                                    .id(item.id)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.top, 4)
                        .padding(.bottom, 8)
                    }
                    .frame(maxHeight: 440)
                    // Inset the viewport itself: scrollTo pins the last row
                    // to the viewport's bottom edge, so in-content padding
                    // alone never shows under it.
                    .padding(.bottom, 6)
                    .onChange(of: center.highlightedIndex) { _, index in
                        guard center.items.indices.contains(index) else { return }
                        proxy.scrollTo(center.items[index].id)
                    }
                }
            }
        }
        // Shrinks with the terminal column in a narrow window.
        .frame(maxWidth: 560)
        .paletteCardChrome()
        .onAppear {
            center.openWindow = openWindow
            // A beat later so focus wins over the terminal NSView, which is
            // first responder when the palette opens.
            DispatchQueue.main.async {
                searchFocused = true
            }
        }
    }

    private func sectionHeader(_ title: String, isFirst: Bool) -> some View {
        Text(title)
            .font(secondaryFont)
            .tracking(PaletteFont.tracking)
            .foregroundStyle(Theme.text(0.38))
            .padding(.leading, 12)
            .padding(.top, isFirst ? 6 : 14)
            .padding(.bottom, 6)
    }

    private func row(_ item: PaletteItem, at index: Int) -> some View {
        PaletteRowView(
            icon: item.icon,
            title: item.title,
            kindLabel: item.kindLabel,
            context: item.context,
            showsFolderGlyph: item.contextSymbol != nil,
            isHighlighted: index == center.highlightedIndex
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                center.highlightedIndex = index
            }
        }
        .onTapGesture {
            center.execute(index)
        }
    }
}

// MARK: - Shared palette chrome

/// One result row — icon slot, title, and trailing context — shared by the
/// ⌘T palette and the Ctrl-Tab HUD. Hover and tap handling stay at the
/// call sites.
/// The drawn modifier and key symbols. Letters stay in the system font.
nonisolated enum ShortcutKeyIcon {
    static let assets = [
        "↩": "KeyReturn12", "⌘": "KeyCommand12", "⇧": "KeyShift12",
        "⌥": "KeyOption12", "⌃": "KeyControl12", "⇥": "KeyTab12",
    ]

    static func asset(for key: String) -> String? { assets[key] }
}

struct PaletteRowView: View {
    @Environment(\.colorScheme) private var colorScheme

    let icon: PaletteItem.Icon
    let title: String
    var kindLabel: String? = nil
    /// Quiet text right after the title: an archived folder's path.
    var detail: String? = nil
    var context: String? = nil
    var showsFolderGlyph: Bool = false
    /// A shortcut's symbols, in one chip at the trailing edge.
    var keys: [String] = []
    let isHighlighted: Bool

    var body: some View {
        HStack(spacing: 10) {
            iconView
                .frame(width: 16, height: 16, alignment: .center)

            HStack(spacing: 8) {
                Text(title)
                    .font(primaryFont)
                    .tracking(PaletteFont.tracking)
                    .foregroundStyle(Theme.text(isHighlighted ? 0.98 : 0.85))
                    .lineLimit(1)

                if let kindLabel {
                    Text(kindLabel)
                        .font(primaryFont)
                        .tracking(PaletteFont.tracking)
                        .foregroundStyle(Theme.text(0.28))
                        .lineLimit(1)
                }

                if let detail {
                    Text(detail)
                        .font(PaletteFont.secondary(Font.Weight.regular.bumped(for: colorScheme)))
                        .tracking(PaletteFont.tracking)
                        .foregroundStyle(Theme.text(isHighlighted ? 0.6 : 0.48))
                        .lineLimit(1)
                        // The name is the last to be cut short.
                        .layoutPriority(-1)
                }
            }

            Spacer(minLength: 16)

            if let context {
                HStack(spacing: 6) {
                    Text(context)
                        .font(PaletteFont.secondary(Font.Weight.regular.bumped(for: colorScheme)))
                        .tracking(PaletteFont.tracking)
                        .foregroundStyle(Theme.text(isHighlighted ? 0.5 : 0.38))
                        .lineLimit(1)
                    if showsFolderGlyph {
                        // The only context symbol today is the folder hint;
                        // drawn with the custom glyph so it matches the
                        // sidebar's folder rows.
                        Image("FolderLineClosed16")
                            .resizable()
                            .renderingMode(.template)
                            .aspectRatio(contentMode: .fit)
                            .foregroundStyle(Theme.text(isHighlighted ? 0.45 : 0.34))
                            .frame(width: 16, height: 16)
                    }
                }
            }

            if !keys.isEmpty {
                HStack(spacing: 2) {
                    ForEach(keys, id: \.self) { key in
                        if let asset = ShortcutKeyIcon.asset(for: key) {
                            Image(asset)
                                .resizable()
                                .renderingMode(.template)
                                .frame(width: 11, height: 11)
                        } else {
                            Text(key)
                        }
                    }
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Theme.text(0.6))
                .padding(.horizontal, 6)
                .frame(height: 20)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.ink.opacity(0.08)))
                .fixedSize()
                // Taller than the text beside it, but the row isn't.
                .padding(.vertical, -2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isHighlighted ? Theme.ink.opacity(0.1) : Color.clear)
        )
    }

    private var primaryFont: Font {
        PaletteFont.paletteRow(Font.Weight.regular.bumped(for: colorScheme))
    }

    @ViewBuilder
    private var iconView: some View {
        switch icon {
        case .process(let process):
            ProcessBadge(process: process)
        case .idleTerminal:
            ProcessBadge(process: nil)
        case .sleeping:
            ProcessBadge(process: nil, isSleeping: true)
        case .symbol(let name):
            Image(systemName: name)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.text(isHighlighted ? 0.9 : 0.7))
        case .line(let name):
            Image(name)
                .renderingMode(.template)
                .foregroundStyle(Theme.text(isHighlighted ? 0.9 : 0.7))
        case .space(let spaceIcon):
            if case .emoji = spaceIcon {
                spaceFallback(spaceIcon)
            } else if IconCatalog.shared.spaceIconEntry(for: spaceIcon) != nil {
                // Always the filled drawing; the highlight changes ink only.
                SpaceIndicatorIcon(
                    icon: spaceIcon, isActive: true, size: 16, surface: .commandK,
                    ink: AnyShapeStyle(Theme.text(isHighlighted ? 0.9 : 0.7))
                )
            } else {
                spaceFallback(spaceIcon)
            }
        }
    }

    /// An emoji, or a symbol the drawn catalog doesn't have.
    @ViewBuilder
    private func spaceFallback(_ spaceIcon: SidebarSpace.Icon) -> some View {
        Group {
            switch spaceIcon {
            case .dot:
                Circle()
                    .fill(Theme.ink.opacity(isHighlighted ? 0.9 : 0.55))
                    .frame(width: 7, height: 7)
            case .symbol(let name):
                Image(systemName: name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.text(isHighlighted ? 0.9 : 0.7))
            case .emoji(let emoji):
                Text(emoji)
                    .font(.system(size: 12))
                    .opacity(isHighlighted ? 1 : 0.7)
            }
        }
    }
}

/// System font (SF Pro) for palette and chrome typography. The system face
/// is a real variable font: weights track the wght axis and Text/Display
/// optical sizing follows point size automatically, so both helpers resolve
/// the same way — they remain distinct only to keep call sites semantic.
/// (Bundled SF Compact was dropped: weight selection is inert for
/// ATS-registered variable fonts and rendered the Black default instance on
/// machines without Apple's dev font pack.)
enum PaletteFont {
    /// Gentle letterspacing across chrome text, on top of SF's own
    /// size-dependent tracking.
    static let tracking: CGFloat = 0.25

    /// The chrome's whole type scale; hierarchy within it comes from weight and
    /// ink. Sidebar row titles and names.
    static func primary(_ weight: Font.Weight = .regular) -> Font {
        if weight == .regular {
            return regularPrimary
        }
        return .system(size: 13, weight: weight)
    }

    /// Regular sidebar text sits at 475 on SF's variable wght axis (400
    /// regular, ~510 medium) when font smoothing is off, which recovers
    /// smoothing's heft while keeping the glyphs crisp. With smoothing on,
    /// plain regular, so the two thickenings don't stack. Resolved once:
    /// CoreText also only reads the smoothing preference at launch.
    private static let regularPrimary: Font = {
        let smoothingOn = UserDefaults.standard.integer(forKey: "AppleFontSmoothing") != 0
        return smoothingOn
            ? .system(size: 13, weight: .regular)
            : Font(variableSystemFont(size: 13, wght: 475))
    }()

    private static func variableSystemFont(size: CGFloat, wght: Double) -> CTFont {
        let base = NSFont.systemFont(ofSize: size)
        let descriptor = base.fontDescriptor.addingAttributes([
            NSFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String):
                [0x7767_6874: wght], // 'wght'
        ])
        return (NSFont(descriptor: descriptor, size: size) ?? base) as CTFont
    }

    /// Row titles in the Command Center and the tab switcher, which float over
    /// the terminal and read a step larger than the sidebar.
    static func paletteRow(_ weight: Font.Weight = .regular) -> Font {
        .system(size: 14, weight: weight)
    }

    /// The pane header's folder and title: between medium and semibold.
    static let paneTitle = Font(variableSystemFont(size: 13, wght: 550))

    /// Row context, section headers and hints.
    static func secondary(_ weight: Font.Weight = .regular) -> Font {
        .system(size: 12, weight: weight)
    }

    /// The Command Center's search field.
    static func input(_ weight: Font.Weight = .regular) -> Font {
        .system(size: 16, weight: weight)
    }
}

/// SwiftUI materials clamp to a grey floor even over pure black; the raw HUD
/// material is the strongest real blur macOS offers. It follows the system
/// appearance, so the palette card frosts dark in dark mode, light in light.
struct PaletteBlurBackdrop: NSViewRepresentable {
    /// Cuts the blur to an outline a clip shape can't give it.
    var maskImage: NSImage?

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .withinWindow
        view.state = .active
        view.maskImage = maskImage
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// The floating-card look shared by the ⌘T palette and the Ctrl-Tab HUD: a
/// black-gradient blur card in front of a hollow blurred ring, separated
/// from the terminal by a diffused slab at the very back instead of a scrim.
struct PaletteCardChrome: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    private var dark: Bool { colorScheme == .dark }

    func body(content: Content) -> some View {
        content
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .background(
                PaletteBlurBackdrop()
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Theme.paletteCardTop,
                                        Theme.paletteCardBottom,
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                    )
                    // Same depth as the floating sidebar: a tight contact
                    // shadow plus a soft lift, lighter on light terminals
                    // where a heavy black halo reads as a smudge.
                    .shadow(color: .black.opacity(dark ? 0.4 : 0.18), radius: 4, y: 2)
                    .shadow(color: .black.opacity(dark ? 0.45 : 0.22), radius: 36, y: 16)
            )
            .padding(3)
            .background(
                // A hollow 3pt ring only — no fill behind the card, so the
                // ring's blur can't grey the card down. Radii stay
                // concentric (17 = 14 + 3).
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .strokeBorder(.ultraThinMaterial, lineWidth: 3)
                    .overlay(
                        RoundedRectangle(cornerRadius: 17, style: .continuous)
                            .strokeBorder(Theme.ink.opacity(0.15), lineWidth: 3)
                    )
            )
            .background(
                // The diffused slab that lifts the card off the terminal.
                // Kept faint: at full strength it reads as a dark smudge,
                // especially on light terminals.
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .fill(Color.black.opacity(dark ? 0.25 : 0.08))
                    .padding(-16)
                    .blur(radius: 40)
                    .offset(y: 16)
            )
    }
}

extension View {
    func paletteCardChrome() -> some View {
        modifier(PaletteCardChrome())
    }
}
