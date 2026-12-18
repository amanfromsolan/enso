import SwiftUI

struct TerminalRootView: View {
    @ObservedObject var store: TerminalSessionStore
    @StateObject private var switcher = TabSwitcher()
    @ObservedObject private var commandCenter = CommandCenter.shared
    @ObservedObject private var addFolder = AddFolderCenter.shared
    @ObservedObject private var updateController = UpdateController.shared
    @Environment(\.openWindow) private var openWindow
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var spaceEditor: SpaceEditorSheet.Mode?
    @State private var isPeeking = false
    // Full screen relocates the sidebar toggle: the titlebar (and the
    // traffic lights with it) lives in the auto-hiding reveal strip there,
    // so a persistent copy sits at the window's top-leading instead.
    @State private var isFullScreen = false
    // Card corner radius, kept concentric with the window's own curve so the
    // frame reads as one shape. Read live off the NSWindow (see
    // WindowCornerRadiusReader); starts at the OS's known value (see
    // initialCardRadius), so a failed read stays put.
    @State private var cardCornerRadius: CGFloat = WindowCornerRadiusReader.initialCardRadius
    @SceneStorage("selectedSessionID") private var storedSelection: String?

    // Inactive-window chrome dim, the standard macOS treatment: sidebar text,
    // icons, and tints drop toward grey while the window isn't key. The
    // terminal card keeps its colors, as terminals conventionally do.
    private var isWindowInactive: Bool { controlActiveState == .inactive }

    /// With the sidebar away, the traffic lights and the sidebar toggle sit
    /// on the terminal card instead of the sidebar.
    private var areControlsOnTerminal: Bool { !store.isSidebarVisible && !isPeeking }

    /// Where the window controls end, from the window's leading edge. The
    /// pane headers start after it when the card runs underneath.
    @State private var windowControlsEnd: CGFloat = 114

    /// Whether the selected tab is a pane of a split container — the
    /// workspace then renders per-pane cards instead of the single card.
    /// True even when the selected pane sleeps: the split still renders,
    /// with that pane wearing its in-pane moon.
    private var isSplitSelection: Bool {
        guard let selection = store.selection else { return false }
        return store.splitContainer(containing: selection) != nil
    }

    var body: some View {
        HStack(spacing: 0) {
            if store.isSidebarVisible {
                sidebarColumn
                // Drag the trailing edge to resize. The handle spans the full
                // height and insets its own hit strip below the top 40pt so it
                // never steals the window-drag strip up in the traffic-light
                // row, while its indicator can still reach the card's top.
                .overlay(alignment: .trailing) {
                    SidebarResizeHandle(store: store)
                }
                // Pinned from a peek, the panel is already on screen, so it
                // appears in place. Shown cold (⌘B), it slides in.
                .transition(
                    isPeeking
                        ? .identity
                        : .move(edge: .leading).combined(with: .opacity)
                )
            }

            // Terminal floats as an inset card on the frosted window. A
            // split selection instead draws each PANE as its own card on
            // the chrome (inside the host view), so the single-card
            // treatment here collapses to values that render nothing —
            // value changes, not structural ones, because swapping the
            // workspace's view identity would tear down the Metal-backed
            // representable mid-switch.
            TerminalWorkspaceView(
                store: store,
                cardCornerRadius: cardCornerRadius,
                windowControlsEnd: windowControlsEnd
            )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // Split: the clip outsets past the workspace so the focused
                // pane's ring, which straddles the card edge, isn't cut off
                // at the old card boundary. (An inset value, not a structural
                // branch: swapping the modifier would recreate the Metal-
                // backed representable.)
                .clipShape(RoundedRectangle(
                    cornerRadius: cardCornerRadius,
                    style: .continuous
                ).inset(by: isSplitSelection ? -60 : 0))
                .overlay {
                    if switcher.isShowingHUD {
                        ZStack {
                            // Dim the terminal behind the HUD; purely visual,
                            // so it never swallows a stray click.
                            Color.black.opacity(0.35)
                                .clipShape(RoundedRectangle(cornerRadius: cardCornerRadius, style: .continuous))
                                .allowsHitTesting(false)

                            TabSwitcherHUD(switcher: switcher, store: store)
                                .padding(.horizontal, 12)
                        }
                    }
                }
                // No leading inset beside the sidebar: the card starts flush
                // at the sidebar's trailing edge, so the resize handle sits
                // exactly where the terminal begins instead of a gutter short
                // of it.
                .padding(EdgeInsets(
                    top: WindowCornerRadiusReader.inset,
                    leading: store.isSidebarVisible ? 0 : WindowCornerRadiusReader.inset,
                    bottom: WindowCornerRadiusReader.inset,
                    trailing: WindowCornerRadiusReader.inset
                ))
                // The gutter above the card reads as titlebar to the eye but
                // belonged to no view, so double-clicks there silently died.
                // An overlay, like the sidebar's: in the window's top band
                // SwiftUI only routes clicks to AppKit handles hosted above
                // the content, never to ones parked behind it. It ends where
                // the card begins, so the card's own handle and the title
                // cluster keep their clicks.
                .overlay(alignment: .top) {
                    WindowDragHandle().frame(height: WindowCornerRadiusReader.inset)
                }
        }
        // The active space's colour over the frost. Nothing at all for an
        // uncoloured space.
        .background {
            SpaceToneGround()
                .spaceTone(from: store.toneDriver)
        }
        // Pinning while peeked commits instantly: the panel is already on
        // screen, and animating the handoff flashes the sidebar untinted
        // for a frame (the frosted NSVisualEffectView composites ahead of
        // its SwiftUI tint). Toggles without a peek (⌘B) keep the spring.
        .animation(
            isPeeking ? nil : .spring(duration: 0.28, bounce: 0.12),
            value: store.isSidebarVisible
        )
        #if ENSO_DEVTOOLS
        // Dev Performance Bar, docked under the sidebar and terminal alike.
        .perfDock(store: store)
        #endif
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TrafficLightInset(
            toneDriver: store.toneDriver,
            isSidebarVisible: store.isSidebarVisible,
            isOnTerminal: areControlsOnTerminal,
            isWindowInactive: isWindowInactive,
            onToggleSidebar: { store.isSidebarVisible.toggle() },
            onFullScreenChange: { isFullScreen = $0 },
            onControlsEndChange: { windowControlsEnd = $0 }
        ))
        // In full screen the toolbar that seats the traffic lights would
        // hold a blank bar across the top. This keeps it away until the
        // pointer reaches the screen's top edge, then slides it in over the
        // content with the menu bar. TrafficLightInset trims what slides in
        // to just the lights.
        .windowToolbarFullScreenVisibility(.onHover)
        // Publishes the window's live corner radius up into the card radius so
        // the two curves stay concentric.
        .background(WindowCornerRadiusReader { cardCornerRadius = $0 })
        .background(
            SidebarMaterial()
                .overlay(Theme.windowWash)
                .ignoresSafeArea()
        )
        .ignoresSafeArea()
        // Hidden sidebar: nearing the left side peeks it back in as a
        // floating panel; it retracts once the pointer passes its edge.
        .overlay(alignment: .leading) {
            if !store.isSidebarVisible {
                ZStack(alignment: .leading) {
                    PeekMouseMonitor(isPeeking: isPeeking, dismissEdge: peekDismissEdge) { peek in
                        withAnimation(.spring(duration: 0.24, bounce: peek ? 0.1 : 0)) {
                            isPeeking = peek
                        }
                    }
                    .frame(width: 0, height: 0)

                    if isPeeking {
                        peekSidebar
                            .transition(.move(edge: .leading))
                    }
                }
                .ignoresSafeArea()
            }
        }
        .onChange(of: store.isSidebarVisible) { _, visible in
            if visible {
                isPeeking = false
            }
        }
        // Above the peek overlay so it stays clickable on a hovered-in
        // sidebar; in full screen this is the only toggle affordance.
        // Centred on the lights' line.
        .overlay(alignment: .topLeading) {
            if isFullScreen {
                TitlebarSidebarToggle(
                    isSidebarVisible: store.isSidebarVisible,
                    isOnTerminal: areControlsOnTerminal,
                    isConcealed: false,
                    isWindowInactive: isWindowInactive,
                    toneDriver: store.toneDriver
                ) {
                    store.isSidebarVisible.toggle()
                }
                .padding(.leading, TitlebarSidebarToggle.fullScreenInset)
                .padding(.top, 15)
            }
        }
        .overlay(alignment: .top) {
            if commandCenter.isOpen {
                ZStack(alignment: .top) {
                    // Scrim: invisible, but swallows clicks outside the
                    // palette to dismiss.
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { commandCenter.close() }
                        .ignoresSafeArea()

                    // Mirror the root layout so the palette centers on the
                    // terminal column, not the whole window.
                    HStack(spacing: 0) {
                        Color.clear
                            .frame(width: store.isSidebarVisible ? store.sidebarWidth : 0)
                            .allowsHitTesting(false)

                        // A fixed-height slot the card top-aligns into: the
                        // slot stays vertically centered, so the search bar
                        // never moves as results grow or shrink.
                        CommandCenterView(center: commandCenter)
                            .padding(.horizontal, 12)
                            .frame(height: 480, alignment: .top)
                            .padding(.bottom, 110)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
        }
        // Add Folder, beside the sidebar's name line.
        .overlay(alignment: .topLeading) {
            if addFolder.isOpen {
                GeometryReader { window in
                    let leading = store.sidebarWidth + 4
                    let card = min(560, window.size.width - leading - AddFolderCard.arrowWidth - 12)
                    ZStack(alignment: .topLeading) {
                        // Invisible, but a click anywhere else closes it,
                        // the button that opened it included.
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { addFolder.close() }

                        AddFolderPopover(center: addFolder)
                            .frame(
                                width: max(0, card) + AddFolderCard.arrowWidth,
                                height: max(0, min(480, window.size.height - 40 - 12)),
                                alignment: .topLeading
                            )
                            .padding(.leading, leading)
                            .padding(.top, 64 - AddFolderCard.arrowCentre)
                    }
                }
                .ignoresSafeArea()
            }
        }
        // Space editor in a native popover, pointing at the sidebar it
        // edits. It hangs off an invisible line at the sidebar's trailing
        // edge rather than the column itself, so it stays put when a peeked
        // sidebar slides away as the popover takes focus. Clicking outside
        // dismisses it like Cancel. No dim: the sidebar and chrome take on
        // the colour live while the pad is dragged.
        .overlay(alignment: .topLeading) {
            Color.clear
                .frame(width: 1)
                .frame(maxHeight: .infinity)
                .allowsHitTesting(false)
                // arrowEdge is the side of the anchor the popover sits on (macOS
                // NSPopover's preferredEdge), so .trailing puts it right of
                // the sidebar with the arrow pointing back at it.
                .popover(item: spaceEditorPopover, attachmentAnchor: .rect(.bounds), arrowEdge: .trailing) { mode in
                    SpaceEditorSheet(mode: mode) { name, icon, colour in
                        switch mode {
                        case .create:
                            store.createSpace(name: name, icon: icon, colour: colour)
                        case .edit(let space):
                            store.updateSpace(space.id, name: name, icon: icon)
                            if store.spaces.first(where: { $0.id == space.id })?.colour != colour {
                                // Saves and drops the preview; the chrome is
                                // already showing this colour, so no jump.
                                store.commitSpaceColour(space.id, colour)
                            }
                        }
                    } onDismiss: {
                        dismissSpaceEditor()
                    } onColourPreview: { hue, strength, settling in
                        // A new space has nothing to preview on yet; its
                        // colour arrives with it on Create.
                        guard case .edit(let space) = mode else { return }
                        previewSpaceColour(space.id, hue: hue, strength: strength, settling: settling)
                    }
                }
                // Padding, not offset: an offset only moves the drawing, and
                // the popover anchors to the layout frame, which would stay
                // at the window's left edge.
                .padding(.leading, store.sidebarWidth)
        }
        // Delete Space's confirmation: the same kind of popover from the
        // same edge, on its own anchor (one popover per view). Any of the
        // Delete Space menu items opens it through CloseConfirmation.
        .overlay(alignment: .topLeading) {
            Color.clear
                .frame(width: 1)
                .frame(maxHeight: .infinity)
                .allowsHitTesting(false)
                .popover(item: spaceDeletionPopover, attachmentAnchor: .rect(.bounds), arrowEdge: .trailing) { pending in
                    if let space = store.spaces.first(where: { $0.id == pending.id }) {
                        DeleteSpaceConfirmation(
                            space: space,
                            warning: CloseConfirmation.spaceStakeWarning(store, space.id)
                        ) {
                            store.pendingSpaceDeletion = nil
                            store.deleteSpace(space.id)
                            restoreTerminalFocus()
                        } onCancel: {
                            dismissSpaceDeletion()
                        }
                    }
                }
                .padding(.leading, store.sidebarWidth)
        }
        // What's New: an owned in-window modal (the space editor was one too
        // before it moved to a popover). Native sheets were tried and rejected (animation too slow, scrim
        // unfixably light-on-light, no styling knobs). Update Now / Skip
        // This Version reply to Sparkle through the controller; close just
        // tucks the sheet away, card stays. The palette's "What's New"
        // command reuses the sheet in changelog mode: the running
        // version's notes, no update buttons.
        .overlay {
            if updateController.isShowingWhatsNew, let notes = updateController.presentedWhatsNewNotes {
                OwnedModalOverlay(onDismiss: dismissWhatsNew) {
                    WhatsNewSheet(
                        content: notes,
                        isUpdatePending: updateController.whatsNewMode == .pendingUpdate
                    ) {
                        updateController.installNow()
                        restoreTerminalFocus()
                    } onSkip: {
                        updateController.skipThisVersion()
                        restoreTerminalFocus()
                    } onDismiss: {
                        dismissWhatsNew()
                    }
                }
            }
        }
        .onAppear {
            restoreSelection()
            switcher.attach(to: store)
            commandCenter.attach(to: store)
            addFolder.attach(to: store)
            #if DEBUG
            // Design scaffold, opt-in: ENSO_WHATS_NEW=1 fakes a found
            // update (sidebar card); =sheet also opens the What's New
            // sheet. Unset, dev launches stay clean.
            if ProcessInfo.processInfo.environment["ENSO_WHATS_NEW"] != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    UpdateController.shared.debugSimulateUpdateFound()
                }
            }
            #endif
            // Screenshot/UI-test hook: sandboxed runners can't send ⌘,.
            if ProcessInfo.processInfo.environment["CMUX_OPEN_SETTINGS"] == "1" {
                openWindow(id: SettingsPanel.windowID)
            }
        }
        // Belt and braces for any path that drops the editor without
        // dismissSpaceEditor: a preview must never be left behind.
        .onChange(of: spaceEditor) { _, editor in
            if editor == nil, store.previewColour != nil {
                store.previewColour = nil
            }
        }
        .onChange(of: store.selection) { _, selection in
            storedSelection = selection?.uuidString
        }
        // The popover is about the space on screen and hangs off the sidebar.
        .onChange(of: store.activeSpaceID) { _, _ in addFolder.close() }
        // ⌘N, ⌘1–9 and ⌃Tab still work under it, and take the keyboard.
        .onChange(of: store.selection) { _, _ in addFolder.close() }
        .onChange(of: store.isSidebarVisible) { _, _ in addFolder.close() }
    }

    /// A peeked sidebar stays out while its Add Folder popover is open.
    private var peekDismissEdge: CGFloat {
        addFolder.isOpen ? .infinity : store.sidebarWidth + PeekMouseMonitor.dismissMargin
    }

    /// The popover's binding. A close from outside (a click elsewhere, the
    /// popover's own Escape) goes through dismissSpaceEditor, like Cancel.
    private var spaceEditorPopover: Binding<SpaceEditorSheet.Mode?> {
        Binding(
            get: { spaceEditor },
            set: { newValue in
                if newValue == nil {
                    if spaceEditor != nil { dismissSpaceEditor() }
                } else {
                    spaceEditor = newValue
                }
            }
        )
    }

    /// The deletion popover's binding: the store's pending space, wrapped
    /// so `.popover(item:)` can key on it. Closing from outside cancels.
    private var spaceDeletionPopover: Binding<PendingSpaceDeletion?> {
        Binding(
            get: { store.pendingSpaceDeletion.map(PendingSpaceDeletion.init) },
            set: { newValue in
                if newValue == nil { dismissSpaceDeletion() }
            }
        )
    }

    private func dismissSpaceDeletion() {
        guard store.pendingSpaceDeletion != nil else { return }
        store.pendingSpaceDeletion = nil
        restoreTerminalFocus()
    }

    private func dismissSpaceEditor() {
        // Cancel, Escape, the close button, a click outside, or after Save: the
        // colour pad's preview never outlives the sheet. Unsaved, the chrome
        // springs back to the saved colour.
        store.previewColour = nil
        spaceEditor = nil
        GhosttySurfaceManager.shared.restoreFocus(to: store.selection)
    }

    /// The sheet's colour pad drives the chrome through the store's preview.
    /// A space icon's context menu can open the sheet on a space that isn't
    /// showing, whose preview the store would ignore; touching the pad
    /// brings that space up first, so the colour is visible while you pick.
    private func previewSpaceColour(_ spaceID: SidebarSpace.ID, hue: Double, strength: Double, settling: Bool) {
        if store.activeSpaceID != spaceID, store.spaces.contains(where: { $0.id == spaceID }) {
            store.activateSpace(spaceID)
        }
        store.previewColour = SpaceColourPreview(spaceID: spaceID, hue: hue, strength: strength, animated: settling)
    }

    private func dismissWhatsNew() {
        updateController.closeWhatsNew()
        restoreTerminalFocus()
    }

    private func restoreTerminalFocus() {
        GhosttySurfaceManager.shared.restoreFocus(to: store.selection)
    }

    /// The sidebar column shared by the docked and peeked presentations. The
    /// top line, the drag band behind it and the inactive-window dim all live
    /// inside SidebarView now: the space menu needs its pager, and the dim
    /// is applied piece by piece there.
    ///
    /// The space tone is scoped to the chrome that draws with it (this
    /// column, the ground, the toggles), not the whole root: a crossfade
    /// frame changes the environment, and the terminal's representable
    /// shouldn't be asked to update for it.
    private var sidebarColumn: some View {
        SidebarView(store: store, spaceEditor: $spaceEditor)
            .frame(width: store.sidebarWidth)
            .spaceTone(from: store.toneDriver)
    }

    /// The hidden sidebar shown as an overlay while the left edge is hovered.
    private var peekSidebar: some View {
        sidebarColumn
            .frame(maxHeight: .infinity)
            .background(
                // Same tint the pinned sidebar sits on, so pinning from a peek
                // doesn't shift the panel's brightness.
                SidebarMaterial()
                    .overlay(Theme.windowWash)
                    .overlay(Rectangle().fill(Tone.surface))
                    .shadow(color: .black.opacity(0.45), radius: 30, x: 10)
            )
            .overlay(alignment: .trailing) {
                Rectangle()
                    .fill(Tone.ink(0.08))
                    .frame(width: 1)
            }
            .spaceTone(from: store.toneDriver)
    }

    private func restoreSelection() {
        guard
            let storedSelection,
            let id = UUID(uuidString: storedSelection),
            store.sessions.contains(where: { $0.id == id })
        else {
            return
        }

        // Non-waking: scene restoration is not a click, so a tab asleep at
        // quit comes back selected but still asleep, showing its card.
        store.setSelection(id, waking: false)
    }
}

/// Scaffold for owned in-window modals: a scrim that dismisses on tap
/// (dimming, unless `dimsBackground` is false: then a clear catcher), with
/// the sheet content layered above it.
private struct OwnedModalOverlay<Content: View>: View {
    let dimsBackground: Bool
    let onDismiss: () -> Void
    let content: Content

    init(dimsBackground: Bool = true, onDismiss: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.dimsBackground = dimsBackground
        self.onDismiss = onDismiss
        self.content = content()
    }

    var body: some View {
        ZStack {
            Color.black.opacity(dimsBackground ? 0.5 : 0)
                .contentShape(Rectangle())
                .onTapGesture { onDismiss() }
                .ignoresSafeArea()
                .transition(.asymmetric(
                    insertion: .opacity.animation(.easeOut(duration: 0.16)),
                    removal: .opacity.animation(.easeOut(duration: 0.07))
                ))

            // Pops in sharpening from a blur while scaling up;
            // leaves with a near-instant fade.
            content
                .transition(.asymmetric(
                    insertion: .modifier(
                        active: ModalPopEffect(progress: 0),
                        identity: ModalPopEffect(progress: 1)
                    )
                    .animation(.spring(duration: 0.18, bounce: 0.24)),
                    removal: .opacity.animation(.easeOut(duration: 0.07))
                ))
        }
    }
}

/// Entrance for owned modals: fades in from a blur while scaling up.
private struct ModalPopEffect: ViewModifier {
    let progress: CGFloat

    func body(content: Content) -> some View {
        content
            .scaleEffect(0.8 + 0.2 * progress)
            .blur(radius: 10 * (1 - progress))
            .opacity(Double(progress))
    }
}

/// Drives the peeked sidebar from the real pointer position: nearing the
/// window's left side reveals it, passing the panel's right edge dismisses
/// it. SwiftUI hover is unreliable over the terminal's NSView (it owns its
/// own tracking areas), so a local monitor watches every move.
private struct PeekMouseMonitor: NSViewRepresentable {
    /// A narrow edge strip: the terminal card starts at x = 6, so anything
    /// wider turns the card's left margin into a live trigger and the
    /// sidebar pops for a pointer merely visiting the terminal's left side.
    static let revealEdge: CGFloat = 12
    /// The pointer must linger in the strip this long before the peek
    /// fires, so a fast sweep through the edge doesn't open the sidebar.
    static let revealDwell: TimeInterval = 0.15
    /// The peek dismisses once the pointer clears the panel's right edge by
    /// this much; added to the live sidebar width rather than baked into a
    /// constant, so a resized sidebar peeks and retracts at the right place.
    static let dismissMargin: CGFloat = 4

    var isPeeking: Bool
    var dismissEdge: CGFloat
    let setPeeking: (Bool) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.start(view: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.isPeeking = isPeeking
        context.coordinator.dismissEdge = dismissEdge
        context.coordinator.setPeeking = setPeeking
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(isPeeking: isPeeking, dismissEdge: dismissEdge, setPeeking: setPeeking)
    }

    @MainActor
    final class Coordinator {
        var isPeeking: Bool
        var dismissEdge: CGFloat
        var setPeeking: (Bool) -> Void
        private weak var view: NSView?
        nonisolated(unsafe) private var monitor: Any?

        init(isPeeking: Bool, dismissEdge: CGFloat, setPeeking: @escaping (Bool) -> Void) {
            self.isPeeking = isPeeking
            self.dismissEdge = dismissEdge
            self.setPeeking = setPeeking
        }

        func start(view: NSView) {
            self.view = view
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.mouseMoved, .leftMouseDragged]
            ) { [weak self] event in
                self?.handle(event)
                return event
            }
        }

        private func handle(_ event: NSEvent) {
            guard let window = view?.window, event.window === window else {
                cancelPendingReveal()
                return
            }
            let x = event.locationInWindow.x
            if isPeeking {
                cancelPendingReveal()
                if x > dismissEdge {
                    setPeeking(false)
                }
            } else if x >= 0, x < PeekMouseMonitor.revealEdge {
                scheduleReveal()
            } else {
                cancelPendingReveal()
            }
        }

        /// One pending reveal at a time; entering the strip arms it, any
        /// movement out of the strip disarms it.
        private var revealWork: DispatchWorkItem?

        private func scheduleReveal() {
            guard revealWork == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    self?.fireRevealIfStillAtEdge()
                }
            }
            revealWork = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + PeekMouseMonitor.revealDwell, execute: work
            )
        }

        /// The dwell can outlive the pointer's interest (it left for another
        /// window, or the strip, without a final event landing here), so the
        /// live position gets the last word.
        private func fireRevealIfStillAtEdge() {
            revealWork = nil
            guard !isPeeking, let window = view?.window else { return }
            let x = window.mouseLocationOutsideOfEventStream.x
            if x >= 0, x < PeekMouseMonitor.revealEdge {
                setPeeking(true)
            }
        }

        private func cancelPendingReveal() {
            revealWork?.cancel()
            revealWork = nil
        }

        func stop() {
            cancelPendingReveal()
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
            monitor = nil
        }

        deinit {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
        }
    }
}

/// Reads the window's live corner radius and hands back the card radius that
/// nests concentrically inside it: `windowRadius − inset`, floored at the
/// inset itself so macOS 15 (square-ish window) still gets a rounded card.
/// macOS 26 with the unified toolbar reports a noticeably larger radius, so
/// the card comes out visibly rounder than that.
///
/// The window is AppKit-side, so a hidden representable pulls it from
/// `view.window` and publishes it up. The read uses the same defensive KVC
/// pattern Ghostty uses (see TerminalViewContainer.windowCornerRadius):
/// `responds(to:)`-guarded and typed as an optional, so a missing or renamed
/// private API fails open to the fixed radius instead of crashing.
struct WindowCornerRadiusReader: NSViewRepresentable {
    /// Card inset from the window edge; also the floor for the computed radius.
    static let inset: CGFloat = 6

    /// The radius to start from, and it has to be right: the card's SwiftUI
    /// clip keeps the radius of its first render, because a later change
    /// doesn't reach the pixels around the Metal-backed terminal (seen on
    /// macOS 27). Split panes round in AppKit and do follow the live read.
    /// macOS 26+ windows are 16pt; earlier ones are 11pt, whose 5pt remainder
    /// stays at the floor.
    static var initialCardRadius: CGFloat {
        if #available(macOS 26, *) {
            return 16 - inset
        }
        return inset
    }

    let onChange: (CGFloat) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.onChange = onChange
        // The window isn't wired up yet inside makeNSView; wait a runloop.
        DispatchQueue.main.async {
            context.coordinator.attach(to: view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onChange = onChange
        // If the window arrived after makeNSView, this catches it.
        context.coordinator.attach(to: nsView.window)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        var onChange: (CGFloat) -> Void = { _ in }
        private weak var window: NSWindow?
        private var observers: [NSObjectProtocol] = []
        /// Last value handed up; publish only on change so the double-read
        /// below doesn't churn SwiftUI state.
        private var lastPublished: CGFloat?

        func attach(to window: NSWindow?) {
            guard let window, self.window !== window else { return }
            self.window = window

            // The radius shifts with window state: fullscreen squares it off,
            // and becoming key is a safe point to re-read once the toolbar
            // (which bumps the radius) has settled.
            let center = NotificationCenter.default
            for name in [
                NSWindow.didBecomeKeyNotification,
                NSWindow.didEnterFullScreenNotification,
                NSWindow.didExitFullScreenNotification,
            ] {
                let token = center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.publish() }
                }
                observers.append(token)
            }

            // The attach-time read races window setup: launched unfocused,
            // AppKit hasn't settled _cornerRadius yet, the read comes back at
            // the floor, and didBecomeKey — the only re-read — never fires
            // until the window is first focused, so the card sat wrong from
            // launch. A short, fixed burst of deferred re-reads (next tick,
            // then ~0.1s and ~0.5s) covers however late setup lands; publish-
            // on-change makes the extras free, and the burst ends — no
            // permanent polling.
            publishIfChanged()
            for delay in [0.1, 0.5] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.publishIfChanged()
                }
            }
            DispatchQueue.main.async { [weak self] in
                self?.publishIfChanged()
            }
        }

        /// Reads now and once more on the next runloop tick: AppKit can settle
        /// the private radius slightly after the notification fires. Two cheap
        /// reads, no timers; the change guard keeps SwiftUI writes to a minimum.
        private func publish() {
            publishIfChanged()
            DispatchQueue.main.async { [weak self] in
                self?.publishIfChanged()
            }
        }

        private func publishIfChanged() {
            let radius = Self.cardRadius(for: window)
            guard radius != lastPublished else { return }
            lastPublished = radius
            onChange(radius)
        }

        /// Read-only private API, the same defensive KVC read Ghostty uses;
        /// fails open to the fixed inset radius when the key is absent.
        static func cardRadius(for window: NSWindow?) -> CGFloat {
            guard
                let window,
                window.responds(to: Selector(("_cornerRadius"))),
                let radius = window.value(forKey: "_cornerRadius") as? CGFloat
            else {
                return WindowCornerRadiusReader.inset
            }
            return max(WindowCornerRadiusReader.inset, radius - WindowCornerRadiusReader.inset)
        }

        func stop() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
        }

        deinit {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
        }
    }
}

/// Owns traffic-light chrome. The lights sit lower than stock via an empty
/// unified toolbar (taller titlebar metrics) — AppKit centers them natively,
/// so the position is stable through every relayout, live resize included;
/// no frame-fighting. They stay put when the sidebar hides: the terminal
/// card slides underneath and the pane header there makes room.
/// Also hosts the sidebar toggle in the titlebar as a "fourth light":
/// constrained to the zoom button with the lights' own gap.
///
/// In full screen AppKit moves the titlebar, real buttons included, into a
/// strip of its own that it reveals at the top edge. The strip is as wide as
/// the screen and would cover the pane header, so its background goes and the
/// lights get a capsule instead.
private struct TrafficLightInset: NSViewRepresentable {
    /// The titlebar toggle lives in its own hosting view, outside the root's
    /// environment, so it takes the space tone straight from the driver.
    var toneDriver: SpaceToneDriver
    var isSidebarVisible: Bool
    var isOnTerminal: Bool
    var isWindowInactive: Bool
    var onToggleSidebar: () -> Void
    /// The coordinator owns full-screen truth (it sees the window, including
    /// one restored straight into full screen at launch) and reports it up.
    var onFullScreenChange: (Bool) -> Void
    /// The toggle's trailing edge, from the window's leading edge.
    var onControlsEndChange: (CGFloat) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            context.coordinator.attach(to: view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.toneDriver = toneDriver
        context.coordinator.onFullScreenChange = onFullScreenChange
        context.coordinator.onControlsEndChange = onControlsEndChange
        context.coordinator.setWindowInactive(isWindowInactive)
        context.coordinator.updateToggle(
            isSidebarVisible: isSidebarVisible, isOnTerminal: isOnTerminal, action: onToggleSidebar
        )
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        private weak var window: NSWindow?
        private var isFullScreen = false
        private var isWindowInactive = false
        var onFullScreenChange: (Bool) -> Void = { _ in }
        var onControlsEndChange: (CGFloat) -> Void = { _ in }
        private var lastControlsEnd: CGFloat?
        var toneDriver: SpaceToneDriver?
        private var isSidebarVisible = true
        private var isOnTerminal = false
        private var toggleAction: () -> Void = {}
        private var toggleHost: NSHostingView<TitlebarSidebarToggle>?
        private var capsuleHost: NSHostingView<FullScreenLightsCapsule>?

        nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
        /// Pointer watchers, only while in full screen.
        nonisolated(unsafe) private var pointerMonitors: [Any] = []

        deinit {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            pointerMonitors.forEach { NSEvent.removeMonitor($0) }
        }

        func attach(to window: NSWindow?) {
            guard let window, self.window !== window else { return }
            self.window = window

            // State restoration relaunches straight into full screen, past the
            // moment SwiftUI's `.onHover` is read, and a toolbar would stay on
            // screen. Without one, AppKit reveals its plain titlebar there
            // until the window first leaves full screen.
            let startsFullScreen = window.styleMask.contains(.fullScreen)
            if !startsFullScreen { installToolbar(in: window) }
            window.titlebarAppearsTransparent = true

            let center = NotificationCenter.default
            observers = [
                center.addObserver(
                    forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.setFullScreen(true) }
                },
                // The strip exists only once the transition is over.
                center.addObserver(
                    forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.trimFullScreenStrip() }
                },
                center.addObserver(
                    forName: NSWindow.willExitFullScreenNotification, object: window, queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.setFullScreen(false) }
                },
            ]

            installToggle(in: window)
            installCapsule(in: window)
            setFullScreen(startsFullScreen, force: true)
            trimFullScreenStrip()
        }

        /// Empty unified toolbar: AppKit gives the titlebar its taller
        /// metrics and vertically centers the traffic lights in it — the
        /// standard technique for lowered lights without frame-fighting.
        private func installToolbar(in window: NSWindow) {
            let toolbar = NSToolbar(identifier: "EnsoTitlebar")
            toolbar.showsBaselineSeparator = false
            window.toolbar = toolbar
            window.toolbarStyle = .unified
        }

        func setWindowInactive(_ inactive: Bool) {
            guard inactive != isWindowInactive else { return }
            isWindowInactive = inactive
            pushToggleState()
        }

        /// Full screen shows a content-hosted toggle instead; conceal the
        /// titlebar copy so the reveal strip doesn't show a duplicate, and
        /// report upward for the SwiftUI overlay.
        private func setFullScreen(_ fullScreen: Bool, force: Bool = false) {
            guard force || fullScreen != isFullScreen else { return }
            isFullScreen = fullScreen
            // Shown by trimFullScreenStrip, once the lights are in the strip.
            if !fullScreen {
                setStripBare(false)
                if let window, window.toolbar == nil { installToolbar(in: window) }
            }
            pushToggleState()
            onFullScreenChange(fullScreen)
            reportControlsEnd()
        }

        private func trimFullScreenStrip() {
            // The plain titlebar is too shallow for the capsule.
            if isFullScreen, window?.toolbar != nil { setStripBare(true) }
        }

        /// Swaps the strip's full-width background for the capsule, or back.
        /// No public API clears that background (checked on macOS 27: toolbar
        /// background visibility, separator style and a clear window all
        /// leave it), so this finds AppKit's view by name. If the name ever
        /// changes, the strip keeps its background and works as before.
        private func setStripBare(_ bare: Bool) {
            capsuleHost?.isHidden = !bare
            let titlebar = window?.standardWindowButton(.closeButton)?.superview
            for view in titlebar?.superview?.subviews ?? [] where view.className == "NSTitlebarBackgroundView" {
                // Not isHidden: AppKit sets that itself and would show it again.
                view.alphaValue = bare ? 0 : 1
            }
            setPassingClicksThrough(bare)
        }

        /// With its background gone the strip is see-through but still as wide
        /// as the screen, and AppKit has it take every click. Let it have only
        /// those on the capsule, so the pane header below keeps working.
        private func setPassingClicksThrough(_ on: Bool) {
            pointerMonitors.forEach { NSEvent.removeMonitor($0) }
            pointerMonitors = []
            guard on else {
                strip?.ignoresMouseEvents = false
                return
            }
            // Global too: on a second display the pointer can reach the lights
            // while another app is active.
            let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
            if let local = NSEvent.addLocalMonitorForEvents(matching: moves, handler: { [weak self] event in
                MainActor.assumeIsolated { self?.aimStrip() }
                return event
            }) { pointerMonitors.append(local) }
            if let global = NSEvent.addGlobalMonitorForEvents(matching: moves, handler: { [weak self] _ in
                MainActor.assumeIsolated { self?.aimStrip() }
            }) { pointerMonitors.append(global) }
            aimStrip()
        }

        /// AppKit's window for the revealed titlebar, while there is one.
        private var strip: NSWindow? {
            guard let host = capsuleHost?.window, host !== window else { return nil }
            return host
        }

        private func aimStrip() {
            // A press that began on a light finishes there.
            guard NSEvent.pressedMouseButtons == 0, let strip, let capsuleHost else { return }
            let capsule = strip.convertToScreen(capsuleHost.convert(capsuleHost.bounds, to: nil))
            let passes = !capsule.contains(NSEvent.mouseLocation)
            if strip.ignoresMouseEvents != passes { strip.ignoresMouseEvents = passes }
        }

        /// Full screen tucks the lights away and leaves only the toggle the
        /// root view draws.
        private func reportControlsEnd() {
            guard let toggleHost else { return }
            let end = isFullScreen
                ? TitlebarSidebarToggle.fullScreenInset + SidebarToggleButton.width
                : toggleHost.convert(toggleHost.bounds, to: nil).maxX
            guard end > 0, end != lastControlsEnd else { return }
            lastControlsEnd = end
            onControlsEndChange(end)
        }

        func updateToggle(isSidebarVisible: Bool, isOnTerminal: Bool, action: @escaping () -> Void) {
            self.isSidebarVisible = isSidebarVisible
            self.isOnTerminal = isOnTerminal
            self.toggleAction = action
            pushToggleState()
        }

        /// Seats the toggle in the titlebar view, pinned to the zoom button
        /// with the same gap the lights keep between themselves — AppKit
        /// moves the lights, the constraint drags the toggle along.
        private func installToggle(in window: NSWindow) {
            guard
                toggleHost == nil,
                let close = window.standardWindowButton(.closeButton),
                let mini = window.standardWindowButton(.miniaturizeButton),
                let zoom = window.standardWindowButton(.zoomButton),
                let titlebar = zoom.superview
            else { return }

            let host = NSHostingView(rootView: currentToggleState())
            host.translatesAutoresizingMaskIntoConstraints = false
            titlebar.addSubview(host)
            let gap = mini.frame.minX - close.frame.maxX
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: zoom.trailingAnchor, constant: gap),
                host.centerYAnchor.constraint(equalTo: zoom.centerYAnchor),
            ])
            toggleHost = host

            // The constraint seats it a layout pass later, and again when
            // the toolbar changes the lights' metrics. A turn later still,
            // so the report never writes view state mid-layout.
            host.postsFrameChangedNotifications = true
            observers.append(NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: host, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.reportControlsEnd() }
            })
        }

        /// Behind the lights and attached to them, so it goes wherever AppKit
        /// puts them.
        private func installCapsule(in window: NSWindow) {
            guard
                capsuleHost == nil, let toneDriver,
                let close = window.standardWindowButton(.closeButton),
                let zoom = window.standardWindowButton(.zoomButton),
                let titlebar = close.superview
            else { return }

            let host = NSHostingView(rootView: FullScreenLightsCapsule(
                isOnTerminal: isOnTerminal, toneDriver: toneDriver
            ))
            host.translatesAutoresizingMaskIntoConstraints = false
            host.isHidden = true
            titlebar.addSubview(host, positioned: .below, relativeTo: close)
            let inset = FullScreenLightsCapsule.inset
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: close.leadingAnchor, constant: -inset),
                host.trailingAnchor.constraint(equalTo: zoom.trailingAnchor, constant: inset),
                host.topAnchor.constraint(equalTo: close.topAnchor, constant: -inset),
                host.bottomAnchor.constraint(equalTo: close.bottomAnchor, constant: inset),
            ])
            capsuleHost = host
        }

        private func pushToggleState() {
            toggleHost?.rootView = currentToggleState()
            if capsuleHost?.rootView.isOnTerminal != isOnTerminal {
                capsuleHost?.rootView.isOnTerminal = isOnTerminal
            }
        }

        private func currentToggleState() -> TitlebarSidebarToggle {
            TitlebarSidebarToggle(
                isSidebarVisible: isSidebarVisible,
                isOnTerminal: isOnTerminal,
                isConcealed: isFullScreen,
                isWindowInactive: isWindowInactive,
                toneDriver: toneDriver,
                action: toggleAction
            )
        }
    }
}

/// What the traffic lights sit on when full screen reveals them. Solid,
/// because it slides in over the sidebar toggle and the pane header. One step
/// up from whatever is below: the sidebar, or the terminal, which can be dark
/// in a light window.
private struct FullScreenLightsCapsule: View {
    static let inset: CGFloat = 10

    var isOnTerminal: Bool
    let toneDriver: SpaceToneDriver
    @ObservedObject private var runtime = GhosttyRuntime.shared
    @Environment(\.colorScheme) private var colorScheme

    init(isOnTerminal: Bool, toneDriver: SpaceToneDriver) {
        self.isOnTerminal = isOnTerminal
        self.toneDriver = toneDriver
    }

    var body: some View {
        let frost = SpaceTone.untintedFrost
        let ink = PaneHeaderInk(scheme: runtime.terminalColorScheme).base
        Capsule()
            .fill(isOnTerminal ? runtime.themeBackground : (colorScheme == .dark ? frost.dark : frost.light).color)
            .overlay(Capsule().fill(isOnTerminal ? AnyShapeStyle(ink.opacity(0.15)) : AnyShapeStyle(Tone.chip)))
            .overlay(Capsule().strokeBorder(
                isOnTerminal ? AnyShapeStyle(ink.opacity(0.1)) : AnyShapeStyle(Tone.ink(0.12)), lineWidth: 0.5
            ))
            .spaceTone(from: toneDriver)
            .accessibilityHidden(true)
    }
}

/// The sidebar toggle with the space tone and the inactive-window dim. The
/// titlebar's copy conceals itself in full screen, where the root view draws
/// its own, and stops taking clicks with it.
private struct TitlebarSidebarToggle: View {
    static let fullScreenInset: CGFloat = 16

    var isSidebarVisible: Bool
    var isOnTerminal: Bool
    var isConcealed: Bool
    var isWindowInactive: Bool
    var toneDriver: SpaceToneDriver?
    var action: () -> Void

    var body: some View {
        if let toneDriver {
            toggle.spaceTone(from: toneDriver)
        } else {
            toggle
        }
    }

    private var toggle: some View {
        SidebarToggleButton(isSidebarVisible: isSidebarVisible, isOnTerminal: isOnTerminal, action: action)
            .opacity(isConcealed ? 0 : (isWindowInactive ? 0.5 : 1))
            .allowsHitTesting(!isConcealed)
            .animation(.easeOut(duration: isConcealed ? 0.15 : 0.2), value: isConcealed)
    }
}

/// Trailing-edge grip that drag-resizes the sidebar. A 6pt hit strip with a
/// 3pt capsule that only shows while hovered or dragging; the drag writes
/// store.sidebarWidth live (the store clamps to its min/max). Shows the
/// standard horizontal-resize cursor over the strip.
private struct SidebarResizeHandle: View {
    @ObservedObject var store: TerminalSessionStore
    /// Width at the moment the drag began; the gesture translates from it so
    /// the pointer stays glued to the edge no matter how far it travels.
    @State private var dragStartWidth: CGFloat?
    @State private var isHovering = false

    private var isActive: Bool { isHovering || dragStartWidth != nil }

    var body: some View {
        ZStack(alignment: .trailing) {
            // Visible indicator: rides the card's full vertical run — the
            // card is inset 6pt from the window top and bottom, so the
            // capsule matches its height. Purely visual; hit-testing stays
            // with the grab strip so the top band keeps dragging the window.
            Capsule()
                .fill(Theme.ink.opacity(isActive ? 0.22 : 0))
                .frame(width: 3)
                .padding(.vertical, WindowCornerRadiusReader.inset)
                .allowsHitTesting(false)

            // Invisible grab area at the edge; wider than the indicator so
            // the pointer catches it without pixel-hunting. Starts below the
            // top 40pt so it never steals the window-drag strip up in the
            // traffic-light row.
            Color.clear
                .frame(width: WindowCornerRadiusReader.inset)
                .contentShape(Rectangle())
                .overlay(ResizeCursor())
                .onHover { isHovering = $0 }
                // Child gesture, so it wins the double-click while the
                // ZStack's zero-distance drag still owns single presses.
                .onTapGesture(count: 2) {
                    withAnimation(.easeOut(duration: 0.18)) {
                        store.setSidebarWidth(TerminalSessionStore.defaultSidebarWidth)
                    }
                }
                .padding(.top, 40)
        }
        .frame(maxHeight: .infinity)
        .gesture(
            // Track in global space: the handle rides the sidebar's trailing
            // edge, so its own local space slides as the width changes and a
            // translation read there oscillates. Global coordinates stay put
            // under the pointer, so the delta from the drag's start location is
            // stable frame to frame.
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { value in
                    let base = dragStartWidth ?? store.sidebarWidth
                    if dragStartWidth == nil { dragStartWidth = base }
                    store.setSidebarWidth(base + (value.location.x - value.startLocation.x))
                }
                .onEnded { _ in dragStartWidth = nil }
        )
    }
}

/// Paints the horizontal-resize cursor over its bounds. A cursor rect (rather
/// than hover push/pop) so AppKit keeps it correct through relayouts and never
/// leaves a stale cursor if the view vanishes mid-hover.
private struct ResizeCursor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { CursorView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class CursorView: NSView {
        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }
    }
}

/// Frosted backdrop that blurs whatever is behind the window.
private struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

#Preview {
    TerminalRootView(store: .preview)
}

extension SpaceEditorSheet.Mode: Identifiable {
    /// For `.popover(item:)`: a different space (or create vs edit) is a
    /// different popover.
    var id: String {
        switch self {
        case .create: "create"
        case .edit(let space): "edit-\(space.id)"
        }
    }
}

/// `.popover(item:)` needs an Identifiable; the pending space's ID is it.
private struct PendingSpaceDeletion: Identifiable {
    let id: SidebarSpace.ID
}
