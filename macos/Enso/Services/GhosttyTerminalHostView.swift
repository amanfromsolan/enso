import AppKit
import Combine
import SwiftUI

/// Hosts the visible terminal area: a single surface for a plain tab, or
/// the whole split layout (every pane's surface, with draggable dividers)
/// when the selected tab belongs to a split container.
struct GhosttyTerminalHostView: NSViewRepresentable {
    @ObservedObject private var runtime = GhosttyRuntime.shared
    /// Optional so the container outlives any one session: swapping (or
    /// clearing) the surfaces happens inside a stable NSView in the same
    /// commit as SwiftUI's redraw. Destroying the representable instead
    /// tears the Metal layer down a frame late, flashing stale content.
    let session: TerminalSession?
    /// The split container the selected tab is a pane of, when it is one.
    let container: SplitContainer?
    let store: TerminalSessionStore
    /// The single card's live corner radius; each split pane card reuses
    /// it so panes read as the same card, only smaller.
    let paneCornerRadius: CGFloat
    let windowControlsEnd: CGFloat

    func makeNSView(context: Context) -> SplitLayoutHostView {
        // Transparent: for the unsplit tab the workspace paints the
        // terminal background behind us; when split, the window chrome
        // must show through the gaps between the pane cards.
        SplitLayoutHostView()
    }

    func updateNSView(_ host: SplitLayoutHostView, context: Context) {
        _ = runtime.themeBackground
        host.windowControlsEnd = windowControlsEnd
        guard let session else {
            host.apply(tree: nil, sessions: [:], surfaces: [:], focusedID: nil)
            return
        }

        // An unsplit sleeping tab renders nothing here: the workspace
        // overlay draws the full sleeping card in the single-card chrome.
        if container == nil, session.isSleeping {
            host.apply(tree: nil, sessions: [:], surfaces: [:], focusedID: nil)
            return
        }

        // A split tab shows its whole container; a plain tab is a
        // single-leaf "tree" through the same layout path.
        let tree: SplitNode = container?.tree ?? .leaf(session.id)

        var sessions: [TerminalSession.ID: TerminalSession] = [:]
        var surfaces: [TerminalSession.ID: GhosttySurfaceView] = [:]
        for id in tree.leafIDs {
            // Resolved against the live store so a pane's surface spawns
            // with its session's current working directory.
            guard let live = store.sessions.first(where: { $0.id == id }) else { continue }
            sessions[id] = live
            // A sleeping pane keeps its card — the host shows the in-pane
            // sleeping view in the terminal's place — but mounts no
            // surface: creating one would respawn the very shell the sleep
            // just put down.
            guard !live.isSleeping else { continue }
            let surface = GhosttySurfaceManager.shared.view(for: live)
            store.wireSurfaceCallbacks(surface, for: id)
            surfaces[id] = surface
        }

        host.store = store
        host.paneCornerRadius = paneCornerRadius
        let containerID = container?.id
        host.onRatioChange = { [weak store] path, ratio in
            guard let containerID else { return }
            store?.updateSplitRatio(containerID: containerID, path: path, ratio: ratio)
        }
        host.onRatioCommit = { [weak store] in
            store?.commitSplitLayout()
        }

        host.apply(tree: tree, sessions: sessions, surfaces: surfaces, focusedID: session.id)
    }
}

/// The stable AppKit container that owns pane geometry: recursively lays
/// out the split tree's surfaces and dividers inside its bounds, keeps
/// surfaces alive across selection changes within a container, and routes
/// divider drags back to the store as ratio updates.
final class SplitLayoutHostView: NSView {
    var onRatioChange: ((SplitPath, Double) -> Void)?
    var onRatioCommit: (() -> Void)?
    /// For the pane headers' rename plumbing; set by the representable
    /// before every apply. Also the source of the cards' space tint.
    weak var store: TerminalSessionStore? {
        didSet {
            guard let store, store !== oldValue else { return }
            tintFeed.attach(to: store.toneDriver)
        }
    }
    /// The space tint every pane card wears, straight from the tone driver
    /// (never through the representable, which must not re-render per
    /// crossfade frame).
    private let tintFeed = TerminalTintFeed()
    /// The card corner radius split panes wear; set by the representable.
    var paneCornerRadius: CGFloat = 6
    /// Where the traffic lights and the sidebar toggle end, from the
    /// window's leading edge. With the sidebar hidden they sit on the top
    /// leading pane, whose header starts after them.
    var windowControlsEnd: CGFloat = 0 {
        didSet {
            if windowControlsEnd != oldValue { needsLayout = true }
        }
    }
    /// How much of each pane's header the window controls cover.
    private var headerLeading: [TerminalSession.ID: CGFloat] = [:]

    private var tree: SplitNode?
    /// The tree with the in-flight divider drag applied. Divider drags stay
    /// LOCAL until mouse-up: routing every mouse event through the store's
    /// @Published containers re-evaluated every observing view (the whole
    /// sidebar) 60+ times a second for zero visible change there. During a
    /// drag the host lays out from this working copy; release pushes the
    /// final ratio through the store once, which also persists it.
    private var dragTree: SplitNode?
    /// The dragged divider's latest (path, ratio), committed on mouse-up.
    private var pendingDragRatio: (path: SplitPath, ratio: Double)?
    private var surfaces: [TerminalSession.ID: GhosttySurfaceView] = [:]
    /// One card per pane, holding that pane's header and surface. When the
    /// layout is split each card wears the app's terminal-card chrome
    /// (rounded corners) so panes sit as individual cards on the window
    /// chrome; the unsplit tab's single card is drawn
    /// by the root view and its lone pane card renders chromeless.
    private var cards: [TerminalSession.ID: PaneCardView] = [:]
    /// Live session snapshots for the panes on screen; kept so a focus
    /// change can rebuild the headers.
    private var sessions: [TerminalSession.ID: TerminalSession] = [:]
    /// One in-pane header per pane (icon + title + cwd), hosted SwiftUI.
    /// Living INSIDE the pane region — never above or across the split —
    /// is what lets the dividers run edge to edge.
    private var headers: [TerminalSession.ID: NSHostingView<PaneHeaderView>] = [:]
    /// The moon view a sleeping pane wears where its terminal would be;
    /// one per sleeping pane, removed the moment the pane wakes.
    private var sleepOverlays: [TerminalSession.ID: NSHostingView<PaneSleepingView>] = [:]
    /// The find bar floating over a pane whose surface has a search up;
    /// mounted and dropped as the surface's search state comes and goes.
    private var searchBars: [TerminalSession.ID: NSHostingView<PaneSearchBar>] = [:]
    private var focusedID: TerminalSession.ID?
    /// The pane last handed first responder by this host. Focus is granted
    /// only when the focused pane changes (or its surface is newly
    /// attached), never on every store publish — a rename field or the
    /// palette holding the keyboard must not have it snatched away by an
    /// unrelated re-render.
    private var lastFocusGrant: TerminalSession.ID?
    private var dividers: [SplitPath: SplitDividerView] = [:]

    /// Top-left origin so layout math reads top-to-bottom like the tree.
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        tintFeed.onChange = { [weak self] tint in
            guard let self else { return }
            for card in self.cards.values {
                card.setTint(tint)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func apply(
        tree: SplitNode?,
        sessions: [TerminalSession.ID: TerminalSession],
        surfaces: [TerminalSession.ID: GhosttySurfaceView],
        focusedID: TerminalSession.ID?
    ) {
        // A structural change under an active drag (pane closed, tab
        // switched) invalidates the working copy; the store's tree wins.
        if dragTree != nil, tree?.leafIDs != self.tree?.leafIDs {
            dragTree = nil
            pendingDragRatio = nil
        }
        self.tree = tree
        self.focusedID = focusedID
        self.sessions = sessions

        // A pane that left the layout (switched tab, closed pane) takes
        // its card — header included — with it; its surface detaches but
        // keeps running in the surface manager. Sleeping panes are still
        // panes (session without surface), so only a missing session
        // removes the card.
        for (id, card) in cards where sessions[id] == nil {
            self.surfaces[id]?.removeFromSuperview()
            card.removeFromSuperview()
            cards.removeValue(forKey: id)
            headers.removeValue(forKey: id)
            sleepOverlays.removeValue(forKey: id)
            searchBars.removeValue(forKey: id)
            headerLeading.removeValue(forKey: id)
        }
        // A pane that fell asleep in place keeps its card but its dead
        // surface view must not linger under the moon — nor its find bar.
        for (id, surface) in self.surfaces where surfaces[id] == nil {
            surface.removeFromSuperview()
            surface.onSearchStateChange = nil
            if let bar = searchBars.removeValue(forKey: id) {
                bar.removeFromSuperview()
            }
        }
        self.surfaces = surfaces

        // Split layouts draw every pane as its own rounded card on the
        // window chrome; the unsplit tab keeps the root view's single-card
        // treatment, so its lone pane renders chromeless.
        let isSplitLayout = if case .split = tree { true } else { false }

        var newlyAttached = false
        for id in sessions.keys {
            let card = cards[id] ?? {
                let card = PaneCardView()
                card.setTint(tintFeed.tint)
                cards[id] = card
                // Below every sibling: dividers overhang the card edges by
                // a few points, and their grab strips must stay on top of
                // cards added later.
                addSubview(card, positioned: .below, relativeTo: nil)
                return card
            }()
            card.setChrome(enabled: isSplitLayout, cornerRadius: paneCornerRadius)
            // The focused pane of a split wears the accent ring (the card
            // gates it off chrome, so an unsplit tab never rings).
            card.setFocused(id == focusedID)

            if let surface = surfaces[id] {
                if surface.superview !== card.content {
                    surface.autoresizingMask = []
                    // Under the header, whose band it starts up into.
                    card.content.addSubview(surface, positioned: .below, relativeTo: nil)
                    newlyAttached = true
                }
                // A woken pane drops its moon.
                if let overlay = sleepOverlays.removeValue(forKey: id) {
                    overlay.removeFromSuperview()
                }
                // The find bar follows the surface's search state; sync now
                // (a tab switched away and back remounts a live search's
                // bar) and on every change from here on.
                let sessionID = id
                surface.onSearchStateChange = { [weak self] state in
                    self?.updateSearchBar(for: sessionID, state: state)
                }
                updateSearchBar(for: id, state: surface.searchState)
            } else {
                // Sleeping pane: the moon view sits where the terminal
                // would. Clicking it is a pick, like clicking a live
                // pane's surface — selection follows, and the selection
                // observer wakes just this pane.
                let sessionID = id
                let rootView = PaneSleepingView { [weak self] in
                    self?.store?.pickPane(sessionID)
                }
                if let overlay = sleepOverlays[id] {
                    overlay.rootView = rootView
                } else {
                    let overlay = NSHostingView(rootView: rootView)
                    overlay.sizingOptions = []
                    overlay.safeAreaRegions = []
                    sleepOverlays[id] = overlay
                    card.content.addSubview(overlay, positioned: .below, relativeTo: nil)
                }
            }

            // Headers live inside the card, above the surface.
            guard let rootView = headerRootView(for: id) else { continue }
            if let header = headers[id] {
                header.rootView = rootView
                card.headerView = header
            } else {
                let header = NSHostingView(rootView: rootView)
                header.sizingOptions = []
                // The card's top band sits under the window's transparent
                // titlebar; by default NSHostingView propagates that as a
                // safe-area inset and SwiftUI shoves the content downward,
                // out of its 40pt frame (hosting views don't clip) — the
                // header rendered mid-card over the terminal. Pane headers
                // are pane chrome, not window chrome: no safe areas.
                header.safeAreaRegions = []
                headers[id] = header
                card.content.addSubview(header)
                card.headerView = header
            }
        }

        layoutPanes()

        if let focusedID, let surface = surfaces[focusedID],
           focusedID != lastFocusGrant || newlyAttached {
            lastFocusGrant = focusedID
            grantFocus(to: surface)
        }
        if focusedID == nil {
            lastFocusGrant = nil
        }
    }

    /// Mounts, refreshes, or removes a pane's find bar to match its
    /// surface's search state. The bar is pane chrome like the header: a
    /// hosted SwiftUI view inside the card, above the surface, framed by
    /// the layout pass at the top-trailing corner of the terminal body.
    private func updateSearchBar(for id: TerminalSession.ID, state: TerminalSearchState?) {
        guard let state, let card = cards[id], let surface = surfaces[id] else {
            if let bar = searchBars.removeValue(forKey: id) {
                // A turn later: the close usually arrives from the ✕ or Esc
                // inside this very view, mid-action. The closure keeps the
                // hosting view alive until it is safely off screen.
                DispatchQueue.main.async { bar.removeFromSuperview() }
            }
            return
        }
        let rootView = PaneSearchBar(
            state: state,
            onNext: { [weak surface] in surface?.navigateSearch(.next) },
            onPrevious: { [weak surface] in surface?.navigateSearch(.previous) },
            onClose: { [weak surface] in
                surface?.endSearch()
                // Deferred a turn like every other field-to-terminal
                // hand-off: SwiftUI is still tearing the field down.
                GhosttySurfaceManager.shared.restoreFocus(to: id)
            }
        )
        if let bar = searchBars[id] {
            bar.rootView = rootView
            if bar.superview !== card.content {
                card.content.addSubview(bar, positioned: .above, relativeTo: surface)
            }
        } else {
            let bar = NSHostingView(rootView: rootView)
            bar.sizingOptions = []
            bar.safeAreaRegions = []
            searchBars[id] = bar
            card.content.addSubview(bar, positioned: .above, relativeTo: surface)
        }
        needsLayout = true
    }

    /// A pane header was clicked: hand the keyboard to that pane's
    /// terminal. Focus syncs the sidebar selection via onFocusGained, so
    /// this one call covers both the already-selected and sibling case.
    private func focusPane(_ id: TerminalSession.ID) {
        guard let surface = surfaces[id] else {
            // A sleeping pane has no surface; treat its header click like
            // any other pick of that tab — same path as the moon body.
            store?.selection = id
            return
        }
        window?.makeFirstResponder(surface)
        // Move the focus ring on the click itself; the store publish that
        // onFocusGained triggers confirms the same state a beat later.
        focusedID = id
        for (cardID, card) in cards {
            card.setFocused(cardID == id)
        }
        // The badge tint keys off focus: rebuild the hosted headers so the
        // gray/colored swap lands on the click, not on the store publish
        // that follows.
        for (headerID, header) in headers {
            if let rootView = headerRootView(for: headerID) {
                header.rootView = rootView
            }
        }
    }

    private func grantFocus(to surface: GhosttySurfaceView) {
        if let window {
            window.makeFirstResponder(surface)
        } else {
            // First appearance: the host isn't in a window yet.
            DispatchQueue.main.async { [weak surface] in
                guard let surface else { return }
                surface.window?.makeFirstResponder(surface)
            }
        }
    }

    override func layout() {
        super.layout()
        layoutPanes()
    }

    // MARK: - Geometry

    /// The gap between pane cards — window chrome showing through. The
    /// divider's grab strip extends a few points past the gap onto the
    /// card edges (see grabOutset), like standard split views, so the
    /// gap stays comfortable to hit.
    static let dividerThickness: CGFloat = 8

    /// How far the divider's invisible grab strip (and hover dots)
    /// overhang the neighboring card edges on each side.
    static let dividerGrabOutset: CGFloat = 4

    /// The absolute floor a divider drag leaves each pane, in points —
    /// room for the header band plus a few lines of terminal. The purely
    /// proportional clamp (SplitBranch.minRatio) compounds under nesting
    /// into slivers; the drag clamps against the real region instead (see
    /// SplitDividerView.clampedRatio).
    static let minPaneExtent: CGFloat = 160

    /// The in-pane header band, sitting on the terminal background inside
    /// the pane. With the 6pt card inset this centres its row on y = 26, the
    /// traffic lights' line: 6 + 40 / 2.
    static let paneHeaderHeight: CGFloat = 40

    /// How far the terminal starts up into the band. The band's height is
    /// set by the traffic lights' line, which leaves 10pt empty under its
    /// icons; the first row takes a little of that back. The header stays on top
    /// and keeps its clicks.
    static let paneHeaderOverlap: CGFloat = 2

    /// Below this pane height the header collapses entirely and the
    /// surface takes every point: the band plus ~3 lines of terminal is
    /// the least that still reads as a terminal with a title — a pane must
    /// never render as a title with no terminal under it.
    static let headerCollapseHeight: CGFloat = paneHeaderHeight + 40
    static let searchBarHeight: CGFloat = 36

    /// The find bar floats inset from the terminal body's top-trailing
    /// corner, shrinking to fit a narrow pane.
    private static func searchBarFrame(in bodyRect: CGRect) -> CGRect {
        let inset: CGFloat = 8
        let width = min(360, max(bodyRect.width - inset * 2, 0))
        return CGRect(
            x: bodyRect.maxX - inset - width, y: bodyRect.minY + inset,
            width: width, height: searchBarHeight
        ).integral
    }

    /// Rebuilds a pane header's content from the current session snapshot;
    /// nil when the pane's session or the store is gone.
    private func headerRootView(for id: TerminalSession.ID) -> PaneHeaderView? {
        guard let session = sessions[id], let store else { return nil }
        return PaneHeaderView(
            session: session,
            store: store,
            focused: id == focusedID,
            leading: headerLeading[id] ?? 0,
            terminalColorScheme: GhosttyRuntime.shared.terminalColorScheme
        ) { [weak self] in
            self?.focusPane(id)
        }
    }

    /// The part of a pane's top edge under the window controls. Measured
    /// back from the card's fixed trailing edge, so it follows this view's
    /// width alone and holds all the way through the sidebar's slide.
    private func controlsOverlap(_ paneRect: CGRect) -> CGFloat {
        guard paneRect.minY == 0, let window else { return 0 }
        let cardX = window.frame.width - WindowCornerRadiusReader.inset - bounds.width
        return max(0, windowControlsEnd - cardX - paneRect.minX)
    }

    private func layoutPanes() {
        // Mid-drag the working copy wins, so panes track the divider live
        // without a store round trip.
        guard let tree = dragTree ?? tree, bounds.width > 0, bounds.height > 0 else {
            dividers.values.forEach { $0.removeFromSuperview() }
            dividers = [:]
            return
        }
        var used: Set<SplitPath> = []
        place(tree, in: bounds, path: SplitPath(), used: &used)
        for (path, divider) in dividers where !used.contains(path) {
            divider.removeFromSuperview()
            dividers.removeValue(forKey: path)
        }
    }

    private func place(_ node: SplitNode, in rect: CGRect, path: SplitPath, used: inout Set<SplitPath>) {
        switch node {
        case .leaf(let id):
            // The pane's card claims the whole region; header and surface
            // stack inside it (card-local coordinates), so nothing ever
            // spans across the gap between panes.
            let paneRect = rect.integral
            cards[id]?.frame = paneRect
            // A pane squeezed under the collapse threshold hides its header
            // outright: whatever height remains belongs to the surface.
            // Not under the window controls, though: they would land on the
            // terminal's text.
            let leading = controlsOverlap(paneRect)
            if leading != headerLeading[id] ?? 0 {
                headerLeading[id] = leading
                if let rootView = headerRootView(for: id) {
                    headers[id]?.rootView = rootView
                }
            }
            let headerHeight = paneRect.height < Self.headerCollapseHeight && leading == 0
                ? 0 : Self.paneHeaderHeight
            headers[id]?.isHidden = headerHeight == 0
            headers[id]?.frame = CGRect(
                x: 0, y: 0,
                width: paneRect.width, height: headerHeight
            )
            // The moon view of a sleeping pane claims the exact region its
            // terminal would.
            let bodyTop = max(headerHeight - Self.paneHeaderOverlap, 0)
            let bodyRect = CGRect(
                x: 0, y: bodyTop,
                width: paneRect.width, height: max(paneRect.height - bodyTop, 0)
            )
            surfaces[id]?.frame = bodyRect
            sleepOverlays[id]?.frame = bodyRect
            searchBars[id]?.frame = Self.searchBarFrame(in: bodyRect)
        case .split(let branch):
            let thickness = Self.dividerThickness
            let firstRect: CGRect
            let dividerRect: CGRect
            let secondRect: CGRect
            if branch.direction == .horizontal {
                let firstWidth = ((rect.width - thickness) * branch.ratio).rounded()
                firstRect = CGRect(x: rect.minX, y: rect.minY, width: max(firstWidth, 0), height: rect.height)
                dividerRect = CGRect(x: firstRect.maxX, y: rect.minY, width: thickness, height: rect.height)
                secondRect = CGRect(
                    x: dividerRect.maxX, y: rect.minY,
                    width: max(rect.maxX - dividerRect.maxX, 0), height: rect.height
                )
            } else {
                let firstHeight = ((rect.height - thickness) * branch.ratio).rounded()
                firstRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: max(firstHeight, 0))
                dividerRect = CGRect(x: rect.minX, y: firstRect.maxY, width: rect.width, height: thickness)
                secondRect = CGRect(
                    x: rect.minX, y: dividerRect.maxY,
                    width: rect.width, height: max(rect.maxY - dividerRect.maxY, 0)
                )
            }

            place(branch.first, in: firstRect, path: path.appending(.first), used: &used)
            place(branch.second, in: secondRect, path: path.appending(.second), used: &used)

            let divider = dividers[path] ?? {
                let view = SplitDividerView()
                view.onDrag = { [weak self] path, ratio in
                    self?.dragDividerRatio(path: path, to: ratio)
                }
                view.onDragEnded = { [weak self] in
                    self?.commitDividerDrag()
                }
                dividers[path] = view
                return view
            }()
            divider.path = path
            divider.direction = branch.direction
            divider.regionRect = rect
            // The frame overhangs the gap onto the card edges: a wider
            // invisible grab strip, and room for the hover dots to draw.
            divider.frame = branch.direction == .horizontal
                ? dividerRect.insetBy(dx: -Self.dividerGrabOutset, dy: 0)
                : dividerRect.insetBy(dx: 0, dy: -Self.dividerGrabOutset)
            if divider.superview !== self {
                // Above the surfaces; the divider owns the seam strip the
                // pane frames leave open, so hit areas never contend.
                addSubview(divider, positioned: .above, relativeTo: nil)
            }
            divider.window?.invalidateCursorRects(for: divider)
            used.insert(path)
        }
    }

    // MARK: - Divider drags

    /// Live divider drag: applies the ratio to the local working tree and
    /// relays out directly, so the panes follow the pointer without the
    /// store (and every sidebar row observing it) hearing each mouse event.
    private func dragDividerRatio(path: SplitPath, to ratio: Double) {
        guard let base = dragTree ?? tree else { return }
        dragTree = base.updatingRatio(at: path, to: ratio)
        pendingDragRatio = (path, ratio)
        layoutPanes()
    }

    /// Mouse-up: the drag's final ratio goes through the store exactly once
    /// — one publish for the whole gesture — and the existing commit path
    /// persists it.
    private func commitDividerDrag() {
        if let pending = pendingDragRatio {
            onRatioChange?(pending.path, pending.ratio)
        }
        dragTree = nil
        pendingDragRatio = nil
        onRatioCommit?()
    }
}

/// One draggable split divider: an invisible strip spanning the chrome
/// gap between two pane cards (overhanging their edges a few points),
/// converting pointer position into the parent split's first-child
/// ratio. The strip itself draws nothing at rest — the gap is the visual
/// — but hovering fades in a quiet affordance pair: three grab dots and
/// a whisper-opacity seam line along the divider's long axis, both kept
/// visible through a drag. The resize cursor covers the strip.
final class SplitDividerView: NSView {
    var path = SplitPath()
    var direction: SplitDirection = .horizontal {
        didSet {
            dots.direction = direction
            layoutDots()
            layoutSeamLine()
            dots.needsDisplay = true
        }
    }
    /// The whole region the parent split divides, in the host's
    /// coordinates; drags map the pointer into this to produce a ratio.
    var regionRect: CGRect = .zero
    var onDrag: ((SplitPath, Double) -> Void)?
    var onDragEnded: (() -> Void)?

    /// The hover affordance: three quiet dots centered in the gap.
    private let dots = SplitDividerDotsView()
    /// The hover/drag seam line: the sidebar insertion line's language
    /// (2pt, rounded caps, accent) at a whisper opacity, running along the
    /// divider's long axis so what's being grabbed reads without shouting.
    private let seamLine = SeamLineView()
    /// Keeps the affordance up while the pointer is dragging outside the
    /// strip (tracking exits don't apply mid-drag, but be explicit).
    private var isDragging = false

    /// The seam line's thickness; cornerRadius at half fully rounds the caps.
    private static let seamLineThickness: CGFloat = 2
    /// Inset from the divider's ends, keeping the rounded caps clear of
    /// the pane cards' rounded corners.
    private static let seamLineEndInset: CGFloat = 6

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        seamLine.wantsLayer = true
        seamLine.layer?.cornerRadius = Self.seamLineThickness / 2
        seamLine.alphaValue = 0
        addSubview(seamLine)
        applySeamLineColor()
        dots.wantsLayer = true
        dots.alphaValue = 0
        // Dots above the line, centered on it.
        addSubview(dots)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutDots()
        layoutSeamLine()
    }

    private func layoutDots() {
        let size = direction == .horizontal
            ? NSSize(width: SplitDividerDotsView.thickness, height: SplitDividerDotsView.length)
            : NSSize(width: SplitDividerDotsView.length, height: SplitDividerDotsView.thickness)
        dots.frame = NSRect(
            x: (bounds.width - size.width) / 2,
            y: (bounds.height - size.height) / 2,
            width: size.width, height: size.height
        )
    }

    /// The seam line runs the divider's long axis, centered across the gap.
    private func layoutSeamLine() {
        let t = Self.seamLineThickness
        let inset = Self.seamLineEndInset
        seamLine.frame = direction == .horizontal
            ? NSRect(
                x: (bounds.width - t) / 2, y: inset,
                width: t, height: max(bounds.height - inset * 2, 0)
            )
            : NSRect(
                x: inset, y: (bounds.height - t) / 2,
                width: max(bounds.width - inset * 2, 0), height: t
            )
    }

    /// The sidebar insertion line's accent, taken down to a whisper —
    /// hover feedback, not a drag indicator. Re-resolved on appearance
    /// changes because CALayer colors don't adapt on their own.
    private func applySeamLineColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            seamLine.layer?.backgroundColor = NSColor.controlAccentColor
                .withAlphaComponent(0.35).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applySeamLineColor()
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .inVisibleRect, .activeInKeyWindow],
            owner: self
        ))
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        fadeAffordance(to: 1)
    }

    override func mouseExited(with event: NSEvent) {
        guard !isDragging else { return }
        fadeAffordance(to: 0)
    }

    /// Quick opacity-only transition — a hover affordance, not a motion
    /// effect.
    private func fadeAffordance(to alpha: CGFloat) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            dots.animator().alphaValue = alpha
            seamLine.animator().alphaValue = alpha
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: direction == .horizontal ? .resizeLeftRight : .resizeUpDown)
    }

    override func mouseDown(with event: NSEvent) {
        // Nothing to record for the ratio — it's absolute (pointer position
        // within the region) — but the affordance must survive the drag
        // even when the pointer leaves the strip.
        isDragging = true
        fadeAffordance(to: 1)
        // Double-click snaps the split back to even halves; the ratio goes
        // through the normal drag path so mouseUp's onDragEnded commits it.
        if event.clickCount == 2 {
            onDrag?(path, 0.5)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let superview else { return }
        let point = superview.convert(event.locationInWindow, from: nil)
        let thickness = SplitLayoutHostView.dividerThickness
        let usable: CGFloat
        let ratio: Double
        if direction == .horizontal {
            usable = regionRect.width - thickness
            guard usable > 0 else { return }
            ratio = (point.x - regionRect.minX - thickness / 2) / usable
        } else {
            usable = regionRect.height - thickness
            guard usable > 0 else { return }
            ratio = (point.y - regionRect.minY - thickness / 2) / usable
        }
        onDrag?(path, Self.clampedRatio(ratio, usable: usable))
    }

    /// The drag-time ratio clamp: converts the absolute pane floor
    /// (SplitLayoutHostView.minPaneExtent) into a per-region ratio bound,
    /// so no drag can squeeze a pane into a sliver no matter how splits
    /// nest. A region too small to give both panes the floor pins the
    /// divider at the midpoint. `SplitBranch.clampRatio` stays as the
    /// persistence backstop for ratios arriving outside a drag.
    static func clampedRatio(_ ratio: Double, usable: CGFloat) -> Double {
        let minExtent = SplitLayoutHostView.minPaneExtent
        guard usable >= minExtent * 2 else { return 0.5 }
        let minRatio = max(minExtent / usable, SplitBranch.minRatio)
        return min(1 - minRatio, max(minRatio, ratio))
    }

    override func mouseUp(with event: NSEvent) {
        isDragging = false
        if !bounds.contains(convert(event.locationInWindow, from: nil)) {
            fadeAffordance(to: 0)
        }
        onDragEnded?()
    }

    /// Display-only layer host for the seam line; never intercepts the
    /// divider's clicks.
    private final class SeamLineView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// The divider's hover affordance: three small dots in the system's
/// secondary ink (appearance-adaptive, quiet on the frost), laid out
/// along the divider's LONG axis — a vertical column on the seam between
/// side-by-side cards, a horizontal row on the seam between stacked ones
/// — and sized to sit centered within the gap. Display only; never
/// intercepts the divider's clicks.
final class SplitDividerDotsView: NSView {
    var direction: SplitDirection = .horizontal

    static let dotDiameter: CGFloat = 2.5
    static let dotGap: CGFloat = 2.5
    static var length: CGFloat { dotDiameter * 3 + dotGap * 2 }
    static var thickness: CGFloat { dotDiameter }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.secondaryLabelColor.setFill()
        let d = Self.dotDiameter
        for index in 0..<3 {
            let offset = CGFloat(index) * (d + Self.dotGap)
            // A horizontal split's divider is a vertical seam: dots stack
            // top-to-bottom. A vertical split's divider runs left-to-right.
            let rect = direction == .horizontal
                ? NSRect(x: (bounds.width - d) / 2, y: offset, width: d, height: d)
                : NSRect(x: offset, y: (bounds.height - d) / 2, width: d, height: d)
            NSBezierPath(ovalIn: rect).fill()
        }
    }
}

// MARK: - Pane card

/// One pane's card: the same treatment as the app's single terminal card
/// — theme background, `Theme.ink` 9% hairline, the soft drop shadow, and
/// continuous rounded corners at the card's own radius — applied per pane
/// when the layout is split, so each pane reads as a mini terminal card
/// sitting on the window chrome. The unsplit tab's chrome is drawn by the
/// root view, so its lone card renders chromeless (flat theme background).
///
/// Structure: the outer view carries the shadow (masksToBounds off, with
/// an explicit shadowPath so the Metal-backed content never forces
/// offscreen shadow rendering); the inner `content` view rounds and clips
/// the header and surface.
final class PaneCardView: NSView {
    /// Rounded clipping container for the pane's header and surface.
    let content: NSView = FlippedContentView()

    /// The focused pane's ring: a 2pt accent stroke hugging the card's
    /// rounded rect (same radius, centered on the edge, so it reads as a
    /// ring around the card rather than an inset box). Only split layouts
    /// wear it — an unsplit tab has no siblings to disambiguate, so it
    /// keeps zero resting chrome. A dedicated shape layer ABOVE the content.
    private let ringLayer = CAShapeLayer()
    private var isFocused = false

    /// Unfocused dim: a scrim in the terminal's own background color, so
    /// content recedes toward its background by the same perceptual step
    /// in light and dark themes alike (Ghostty's unfocused-split
    /// treatment — an alpha fade would instead blend toward whatever
    /// chrome sits behind the card, flipping character between themes).
    /// A bare CALayer never participates in hit-testing.
    private let scrimLayer = CALayer()
    private static let scrimOpacity: Float = 0.25

    /// The active space's tint (x/terminal.js, ≤ 3%): a translucent fill
    /// in the hue over the whole card, header included. Above the scrim, so
    /// every pane's background takes the same tint and the unfocused dim
    /// still recedes toward it (tint over scrim is exactly a scrim in the
    /// tinted background colour). Hidden with no colour. A bare CALayer, so
    /// clicks, selection, links, cursor rects and drops never see it.
    private let tintLayer = CALayer()

    /// The pane's header hosting view. The focus treatment fades it —
    /// title, breadcrumb, and all — so an unfocused pane's header reads
    /// as deactivated the way a background window's titlebar does. The
    /// terminal body itself stays at full strength.
    weak var headerView: NSView? {
        didSet {
            guard headerView !== oldValue else { return }
            applyRingVisibility(animated: false)
        }
    }

    static let focusRingWidth: CGFloat = 6

    private var chromeEnabled = false
    private var cornerRadius: CGFloat = 0

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        content.wantsLayer = true
        content.layer?.masksToBounds = true
        content.layer?.cornerCurve = .continuous
        content.layer?.backgroundColor = NSColor(GhosttyRuntime.shared.themeBackground).cgColor
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
        // Inside the clipped content so the rounded corners contain it;
        // zPosition lifts it above the surface and header backing layers.
        scrimLayer.backgroundColor = NSColor(GhosttyRuntime.shared.themeBackground).cgColor
        scrimLayer.opacity = 0
        scrimLayer.zPosition = 10
        content.layer?.addSublayer(scrimLayer)
        tintLayer.isHidden = true
        tintLayer.zPosition = 11
        content.layer?.addSublayer(tintLayer)
        // Added after the content subview so the stroke draws above the
        // card's clipped edge (its outer half lives past the bounds, which
        // masksToBounds = false on this view leaves visible).
        ringLayer.fillColor = nil
        ringLayer.lineWidth = Self.focusRingWidth
        ringLayer.opacity = 0
        layer?.addSublayer(ringLayer)
        applyRingColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setChrome(enabled: Bool, cornerRadius radius: CGFloat) {
        let background = NSColor(GhosttyRuntime.shared.themeBackground).cgColor
        content.layer?.backgroundColor = background
        scrimLayer.backgroundColor = background
        chromeEnabled = enabled
        cornerRadius = radius
        content.layer?.cornerRadius = enabled ? radius : 0
        updateRingPath()
        // A chrome flip (split ⇄ unsplit) snaps rather than fades: the
        // whole card treatment changes in the same commit.
        applyRingVisibility(animated: false)
    }

    /// The space tint, pushed by the host's `TerminalTintFeed` (every
    /// crossfade frame while one runs).
    func setTint(_ tint: ToneRGB) {
        TerminalTint.apply(tint, to: tintLayer)
    }

    /// Focus moved between panes: fade the ring over rather than popping
    /// it. Only meaningful on split cards — the chrome gate above keeps an
    /// unsplit tab's lone card ringless no matter what focus says.
    func setFocused(_ focused: Bool) {
        guard focused != isFocused else { return }
        isFocused = focused
        applyRingVisibility(animated: true)
    }

    override func layout() {
        super.layout()
        updateRingPath()
    }

    /// The one guaranteed-synchronous hook on every resize: a plain NSView
    /// gets no reliable layout() call after the host assigns its frame, so
    /// the ring must chase the frame here.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateRingPath()
    }

    /// The ring chases the card frame with implicit animations off — a
    /// divider drag resizes cards every mouse event, and the ring must track
    /// rigidly, never wobble after the frame.
    private func updateRingPath() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ringLayer.frame = bounds
        scrimLayer.frame = content.bounds
        tintLayer.frame = content.bounds
        let radius = min(cornerRadius, min(bounds.width, bounds.height) / 2)
        ringLayer.path = CGPath(
            roundedRect: bounds,
            cornerWidth: radius, cornerHeight: radius,
            transform: nil
        )
        CATransaction.commit()
    }

    /// Shows the ring only while this card is the focused pane OF A SPLIT,
    /// and drops the unfocused siblings to 90% so the eye lands on the
    /// live pane. The focus question doesn't exist for a lone card, so the
    /// unsplit tab keeps zero resting chrome and full brightness.
    private func applyRingVisibility(animated: Bool) {
        CATransaction.begin()
        if animated {
            CATransaction.setAnimationDuration(0.1)
        } else {
            CATransaction.setDisableActions(true)
        }
        ringLayer.opacity = chromeEnabled && isFocused ? 1 : 0
        scrimLayer.opacity = chromeEnabled && !isFocused ? Self.scrimOpacity : 0
        CATransaction.commit()

        // The content view's backing layer ignores CATransaction for
        // implicit animation, so the dim goes through the view animator.
        let headerAlpha: CGFloat = chromeEnabled && !isFocused ? 0.55 : 1
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.1
                headerView?.animator().alphaValue = headerAlpha
            }
        } else {
            headerView?.alphaValue = headerAlpha
        }
    }

    /// Accent (respects the user's system accent setting) at a weight that
    /// reads clearly without shouting. Re-resolved on appearance changes
    /// because CALayer colors don't adapt on their own.
    private func applyRingColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            ringLayer.strokeColor = NSColor.controlAccentColor
                .withAlphaComponent(0.7).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyRingColor()
    }

    /// Header/surface frames are computed top-down; a flipped container
    /// keeps the math identical to the host's.
    private final class FlippedContentView: NSView {
        override var isFlipped: Bool { true }
    }
}

// MARK: - Pane header

/// The header INSIDE each pane: the tab's folder, its badge and title, the
/// working directory's name, and the pane controls, on one row. It sheds parts
/// as the pane narrows, in the order they matter least: the directory, the folder's
/// name, the controls (into one menu), then the folder itself.
///
/// The folder and the title cluster own their clicks. The rest is window
/// chrome: drag to move, double-click to zoom. With a 50/50 split the
/// headers are the whole window top, so that remainder matters.
struct PaneHeaderView: View {
    let session: TerminalSession
    let store: TerminalSessionStore
    /// False only for the unfocused members of a split: their badge grays
    /// out, so the colored mark always names the pane holding the keyboard.
    let focused: Bool
    /// Width covered by the window controls, when the pane runs under them.
    var leading: CGFloat = 0
    // A value on the hosted root makes a theme change visible to SwiftUI's
    // diff even when the session and header layout are unchanged.
    let terminalColorScheme: ColorScheme
    let onActivate: () -> Void

    @State private var isRenaming = false
    @State private var draftTitle = ""
    @FocusState private var renameFieldFocused: Bool

    private static let leadingInset: CGFloat = 14
    private static let trailingInset: CGFloat = 7

    private var ink: PaneHeaderInk { PaneHeaderInk(scheme: terminalColorScheme) }

    var body: some View {
        GeometryReader { proxy in
            row(width: proxy.size.width)
                .frame(width: proxy.size.width, height: proxy.size.height)
        }
        // Drag + double-click-zoom handled in AppKit, not SwiftUI: a
        // WindowDragGesture claims the mouse-down to start dragging, so a
        // paired .onTapGesture(count: 2) never recognizes and zoom silently
        // did nothing. WindowDragHandle reads the raw clickCount instead.
        // Sits behind the title cluster, whose own double-click (rename)
        // keeps taking precedence.
        .background(WindowDragHandle())
        // Click-away while renaming: keep the edit (matching focus-loss
        // behavior) and let the click do its normal job — same contract as
        // the sidebar's inline renames.
        .background(
            RenameClickAway(active: isRenaming) {
                commitRename()
            }
        )
        .onChange(of: renameFieldFocused) { _, focused in
            if !focused, isRenaming {
                commitRename()
            }
        }
        .environment(\.colorScheme, terminalColorScheme)
    }

    private func row(width: CGFloat) -> some View {
        let start = leading > 0 ? leading + 18 : Self.leadingInset
        let folded = width - leading < 230
        let room = width - start - trailingWidth(folded: folded)

        return HStack(spacing: 0) {
            HStack(spacing: 0) {
                if room >= 145 {
                    PaneFolderPicker(
                        store: store, sessionID: session.id, compact: room < 240,
                        maxWidth: min(164, room * 0.34), ink: ink
                    )
                    .layoutPriority(2)
                }

                if room >= 20 {
                    titleCluster(room: room)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 9)

            #if DEBUG
            if !folded {
                DevBadge()
                    .fixedSize()
                    .padding(.trailing, 8)
            }
            #endif

            if width - leading >= 38 {
                PaneHeaderControls(session: session, store: store, folded: folded, ink: ink)
            }
        }
        .padding(.leading, start)
        .padding(.trailing, Self.trailingInset)
        .overlay(alignment: .leading) {
            if leading > 0, room > 40 {
                Rectangle()
                    .fill(ink.line)
                    .frame(width: 1, height: 14)
                    .padding(.leading, leading + 8)
            }
        }
    }

    private func titleCluster(room: CGFloat) -> some View {
        let showsDirectory = room >= 400

        return HStack(spacing: 0) {
            // Half the row at most, so a long title leaves the directory
            // readable.
            HugWidth(max: showsDirectory ? room * 0.5 : room) {
                title
            }
            .layoutPriority(1)

            if showsDirectory {
                Text(directoryName)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(ink.secondary)
                    .lineLimit(1)
                    .padding(.leading, 12)
                    .help(session.workingDirectory)
            }
        }
        .contentShape(Rectangle())
        // One immediate gesture reading the raw click count (the
        // sidebar rows' pattern): pairing single+double TapGestures
        // would hold every click for the double-click interval. The
        // first click focuses this pane's terminal — never steals the
        // keyboard for the header — and the second begins the rename.
        .simultaneousGesture(TapGesture().onEnded {
            guard !isRenaming else { return }
            switch NSApp.currentEvent?.clickCount {
            case 1: onActivate()
            case 2: beginRename()
            default: break
            }
        })
    }

    /// The working directory's own name, "~" for home. The full path is in
    /// its tooltip.
    private var directoryName: String {
        ((session.workingDirectory as NSString).abbreviatingWithTildeInPath as NSString).lastPathComponent
    }

    /// What the controls, and the gap before them, take from the row.
    private func trailingWidth(folded: Bool) -> CGFloat {
        var width = PaneHeaderControls.width(folded: folded) + 16
        #if DEBUG
        if !folded { width += 40 }
        #endif
        return width
    }

    private var title: some View {
        HStack(spacing: 8) {
            PaneHeaderBadge(
                process: session.runningProcess,
                sleeping: session.isSleeping,
                ink: ink.base
            )
            .grayscale(focused ? 0 : 1)
            .frame(width: 20, height: 20)

            if isRenaming {
                PaneRenameField(
                    font: PaletteFont.paneTitle,
                    ink: ink.primary,
                    colorScheme: terminalColorScheme,
                    draftTitle: $draftTitle,
                    focused: $renameFieldFocused,
                    onCommit: {
                        commitRename()
                        restoreTerminalFocus()
                    },
                    onCancel: {
                        isRenaming = false
                        restoreTerminalFocus()
                    }
                )
            } else {
                Text(session.title)
                    .font(PaletteFont.paneTitle)
                    .foregroundStyle(ink.primary)
                    .lineLimit(1)
                    .help(session.title)
            }
        }
    }

    // MARK: Rename

    private func beginRename() {
        guard !isRenaming else { return }
        draftTitle = session.title
        isRenaming = true
        renameFieldFocused = true
    }

    /// Commit doubles as cancel: a blanked or untouched title leaves the
    /// session alone.
    private func commitRename() {
        guard isRenaming else { return }
        isRenaming = false
        let trimmed = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != session.title else { return }
        store.rename(session, to: trimmed)
    }

    /// Ending a rename leaves first responder parked nowhere, so Return
    /// stops reaching the shell; hand the keyboard back to the terminal.
    private func restoreTerminalFocus() {
        GhosttySurfaceManager.shared.restoreFocus(to: store.selection)
    }
}

/// The header's colours. Black or white by the terminal background's
/// luminance, never the app appearance: the header sits on the Ghostty
/// theme.
struct PaneHeaderInk: Equatable {
    let scheme: ColorScheme

    var base: Color { scheme == .light ? .black : .white }
    var primary: Color { base.opacity(0.92) }
    var secondary: Color { base.opacity(scheme == .light ? 0.68 : 0.63) }
    var line: Color { base.opacity(0.14) }
    var hover: Color { base.opacity(0.09) }
    var pressed: Color { base.opacity(0.14) }
}

/// The header's own line icons, on a 16pt grid. Stroke them, except the
/// dots, which fill.
nonisolated enum PaneHeaderGlyph: Shape {
    case splitRight, splitDown, close, more, chevronDown

    func path(in rect: CGRect) -> Path {
        var path = Path()
        func line(_ points: [(CGFloat, CGFloat)]) {
            path.addLines(points.map { CGPoint(x: $0.0, y: $0.1) })
        }
        switch self {
        case .splitRight, .splitDown:
            path.addRoundedRect(
                in: CGRect(x: 1.5, y: 2.5, width: 13, height: 11),
                cornerSize: CGSize(width: 2.5, height: 2.5), style: .circular
            )
            line(self == .splitRight ? [(9.5, 2.5), (9.5, 13.5)] : [(1.5, 9.5), (14.5, 9.5)])
        case .close:
            line([(4, 4), (12, 12)])
            line([(12, 4), (4, 12)])
        case .more:
            for x in [3.5, 8, 12.5] {
                path.addEllipse(in: CGRect(x: x - 1.3, y: 6.7, width: 2.6, height: 2.6))
            }
        case .chevronDown:
            line([(4, 6), (8, 10), (12, 6)])
        }
        return path.applying(
            CGAffineTransform(translationX: rect.minX, y: rect.minY)
                .scaledBy(x: rect.width / 16, y: rect.height / 16)
        )
    }
}

/// The header's trailing controls: split right, split down, close. Sleep is
/// deliberately NOT here — it stays the sidebar row's and the palette's
/// business, where the pinned two-step exit already lives. A pane too narrow
/// for the row folds all three into one menu, so no action becomes
/// unreachable.
private struct PaneHeaderControls: View {
    let session: TerminalSession
    let store: TerminalSessionStore
    let folded: Bool
    let ink: PaneHeaderInk

    @StateObject private var menu = PaneHeaderMenu()

    static let buttonSize: CGFloat = 30
    static let buttonSpacing: CGFloat = 2

    static func width(folded: Bool) -> CGFloat {
        folded ? buttonSize : 3 * buttonSize + 2 * buttonSpacing
    }

    var body: some View {
        HStack(spacing: Self.buttonSpacing) {
            if folded {
                // An ordinary control button, not a SwiftUI Menu: the
                // menuStyle wrappers impose their own label metrics and drop
                // a custom one outright. The menu itself is a real NSMenu
                // popped from the mark (see PaneHeaderMenu).
                PaneHeaderControlButton(
                    glyph: .more,
                    tip: PaneControlTip(title: "More Pane Actions"),
                    ink: ink,
                    forcedHover: menu.isOpen
                ) {
                    menu.present(items: menuItems)
                }
                .background(PaneHeaderMenuAnchor(menu: menu))
            } else {
                PaneHeaderControlButton(
                    glyph: .splitRight,
                    tip: PaneControlTip(title: "Split Right", keys: ["⌘", "D"]),
                    ink: ink
                ) {
                    split(.horizontal)
                }

                PaneHeaderControlButton(
                    glyph: .splitDown,
                    tip: PaneControlTip(title: "Split Down", keys: ["⇧", "⌘", "D"]),
                    ink: ink
                ) {
                    split(.vertical)
                }

                PaneHeaderControlButton(
                    glyph: .close,
                    tip: PaneControlTip(title: "Close Pane", keys: ["⌘", "W"]),
                    ink: ink,
                    action: close
                )
            }
        }
        .frame(height: Self.buttonSize)
    }

    /// The chords ride as real key equivalents so the menu draws them the
    /// way every AppKit menu does; they bind only while the popup is
    /// tracking, so nothing here contends with the menu bar's ⌘D.
    private var menuItems: [PaneHeaderMenu.Item] {
        [
            PaneHeaderMenu.Item(
                title: "Split Right",
                symbol: "square.split.2x1",
                key: "d",
                modifiers: .command
            ) { split(.horizontal) },
            PaneHeaderMenu.Item(
                title: "Split Down",
                symbol: "square.split.1x2",
                key: "d",
                modifiers: [.command, .shift]
            ) { split(.vertical) },
            PaneHeaderMenu.Item(
                title: "Close Pane",
                symbol: "xmark",
                key: "w",
                modifiers: .command,
                action: close
            ),
        ]
    }

    private func close() {
        guard CloseConfirmation.consentsToClose(store, sessionIDs: [session.id]) else { return }
        store.close(sessionID: session.id)
    }

    /// splitSelection grows the split from the store's SELECTION, so a
    /// control in an unfocused pane's header hands that pane the selection
    /// first — the new pane always opens beside the header that was clicked.
    private func split(_ direction: SplitDirection) {
        if store.selection != session.id {
            store.setSelection(session.id, waking: true)
        }
        store.splitSelection(direction: direction)
    }
}

/// One control in the pane header's trailing cluster: the sidebar's
/// HoverIconButton treatment, redrawn in the terminal ink so it stays
/// legible on the Ghostty theme instead of the app chrome, with the custom
/// tooltip in place of `.help` — the stock one is slow, unstyleable, and
/// would arrive in app-chrome colors on a terminal-colored strip.
private struct PaneHeaderControlButton: View {
    let glyph: PaneHeaderGlyph
    let tip: PaneControlTip
    let ink: PaneHeaderInk
    /// Held lit while the mark's own menu is open, so the wash doesn't drop
    /// the moment the popup takes the pointer.
    var forcedHover = false
    let action: () -> Void

    @State private var isHovered = false
    @State private var anchor = PaneControlAnchorBox()

    var body: some View {
        Button {
            PaneControlTooltip.shared.hide(from: anchor)
            action()
        } label: {
            mark
                .frame(width: 16, height: 16)
                .foregroundStyle(isLit ? ink.primary : ink.secondary)
                .frame(width: PaneHeaderControls.buttonSize, height: PaneHeaderControls.buttonSize)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(ink.base.opacity(isLit ? 0.1 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(PaneControlAnchorView(box: anchor))
        .onHover { hovering in
            isHovered = hovering
            if hovering {
                PaneControlTooltip.shared.show(tip, ink: ink.base, from: anchor)
            } else {
                PaneControlTooltip.shared.hide(from: anchor)
            }
        }
        .onDisappear { PaneControlTooltip.shared.hide(from: anchor) }
        .accessibilityLabel(tip.title)
    }

    private var isLit: Bool { isHovered || forcedHover }

    @ViewBuilder
    private var mark: some View {
        if glyph == .more {
            glyph.fill()
        } else {
            glyph.stroke(style: StrokeStyle(lineWidth: 1.15, lineCap: .round, lineJoin: .round))
        }
    }
}

// MARK: - Pane header menus

/// The header's menus (folders, and the folded controls), as a real NSMenu
/// popped from the mark. SwiftUI's `Menu` was the obvious route and the
/// wrong one: every macOS menu style imposes its own label metrics, which
/// dropped the custom glyph entirely. Popping AppKit's menu ourselves keeps
/// the mark an ordinary button and hands back genuine open/close callbacks.
@MainActor
final class PaneHeaderMenu: NSObject, ObservableObject, NSMenuDelegate {
    struct Item {
        let title: String
        var symbol: String?
        var image: NSImage?
        var key: String = ""
        var modifiers: NSEvent.ModifierFlags = []
        var isChecked = false
        var indentation = 0
        var isSeparator = false
        let action: () -> Void

        static var separator: Item { Item(title: "", isSeparator: true) {} }
    }

    @Published private(set) var isOpen = false
    /// The mark the menu drops from; set by PaneHeaderMenuAnchor.
    weak var anchor: NSView?

    func present(items: [Item], gap: CGFloat = 0) {
        guard let anchor else { return }
        let menu = NSMenu()
        menu.delegate = self
        // Our own enablement, not the responder chain's guesswork.
        menu.autoenablesItems = false
        for item in items {
            guard !item.isSeparator else {
                menu.addItem(.separator())
                continue
            }
            let entry = ActionItem(item)
            entry.image = item.image
                ?? item.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            entry.state = item.isChecked ? .on : .off
            entry.indentationLevel = item.indentation
            menu.addItem(entry)
        }
        // Dropped from the mark's lower edge; the hosting view's flippedness
        // decides which edge that is in local coordinates.
        let origin = NSPoint(x: 0, y: anchor.isFlipped ? anchor.bounds.maxY + gap : -gap)
        menu.popUp(positioning: nil, at: origin, in: anchor)
    }

    func menuWillOpen(_ menu: NSMenu) {
        isOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        isOpen = false
    }

    /// NSMenuItem carries a target/action pair, not a closure; this is the
    /// thinnest bridge that lets the menu be described inline in the view.
    private final class ActionItem: NSMenuItem {
        private let handler: () -> Void

        init(_ item: Item) {
            handler = item.action
            super.init(title: item.title, action: #selector(fire), keyEquivalent: item.key)
            keyEquivalentModifierMask = item.modifiers
            target = self
        }

        @available(*, unavailable)
        required init(coder: NSCoder) {
            fatalError("init(coder:) is not supported")
        }

        @objc private func fire() {
            handler()
        }
    }
}

/// Hands a header menu the AppKit view to drop from — the mark's own backing
/// view. Never takes a click; the button in front owns them.
struct PaneHeaderMenuAnchor: NSViewRepresentable {
    let menu: PaneHeaderMenu

    func makeNSView(context: Context) -> NSView {
        let view = AnchorView()
        menu.anchor = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        menu.anchor = nsView
    }

    private final class AnchorView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

// MARK: - Pane control tooltip

/// What a control's tooltip says: the action, and the chord that runs it
/// from the keyboard. Every chord here runs the same store call its mark
/// does — ⌘W is `close(sessionID:)` outright (TerminalCommands), the same
/// as the ×. They act on the SELECTION, so on an unfocused pane's header
/// the chord reaches the focused pane instead; that is the ordinary tab-UI
/// contract (⌘W in Safari means the same), and it holds equally for the
/// split marks. `keys` is empty when an action has no binding at all.
private struct PaneControlTip: Equatable {
    let title: String
    var keys: [String] = []
}

/// A stable handle on one control's backing view, so the tooltip knows what
/// it is anchored to and who asked for it.
private final class PaneControlAnchorBox {
    weak var view: NSView?
}

private struct PaneControlAnchorView: NSViewRepresentable {
    let box: PaneControlAnchorBox

    func makeNSView(context: Context) -> NSView {
        let view = AnchorView()
        box.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        box.view = nsView
    }

    private final class AnchorView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Presents the pane controls' tooltip in its own borderless child window.
/// A SwiftUI overlay was not an option: the header is an NSHostingView 40pt
/// tall inside a masked pane card, so anything drawn below the band is
/// clipped away — and shrinking the tip to fit the band would be solving
/// the wrong problem. A child window draws wherever it likes, orders and
/// moves with its parent, and ignores the mouse entirely. One instance for
/// the whole app, so only one tip is ever up.
@MainActor
private final class PaneControlTooltip {
    static let shared = PaneControlTooltip()

    /// Long enough that sweeping the cluster doesn't strobe tips, short
    /// enough to feel like an answer rather than a wait.
    private static let appearDelay: TimeInterval = 0.4
    /// How long a dismissed tip stays up waiting for a neighbour to claim
    /// it. AppKit delivers the old control's hover-EXIT before the new
    /// one's hover-enter, so without this window the neighbour-swap fast
    /// path below is unreachable by construction — `isVisible` is always
    /// already false by the time the next control asks — and sweeping the
    /// cluster makes the tip blink out and re-serve the 400ms wait at
    /// every stop. Short enough that leaving the cluster still reads as an
    /// immediate dismissal.
    private static let dismissGrace: TimeInterval = 0.1
    /// The gap between the mark's lower edge and the tip.
    private static let anchorGap: CGFloat = 7

    private var window: NSWindow?
    private var owner: PaneControlAnchorBox?
    private var isVisible = false
    private var token = 0
    /// The pending grace-window dismissal, held so an arriving neighbour
    /// can cancel it and adopt the tip that is still on screen.
    private var pendingDismiss: DispatchWorkItem?

    private init() {}

    func show(_ tip: PaneControlTip, ink: Color, from box: PaneControlAnchorBox) {
        // Whatever was on its way out is now this control's to keep.
        pendingDismiss?.cancel()
        pendingDismiss = nil
        owner = box
        token &+= 1
        let pending = token
        // Once a tip is already up — including one inside its dismissal
        // grace — sweeping to a neighbour swaps at once; the delay is the
        // cost of the first one only.
        guard !isVisible else {
            present(tip, ink: ink, from: box)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.appearDelay) { [weak self] in
            guard let self, self.token == pending, self.owner === box else { return }
            self.present(tip, ink: ink, from: box)
        }
    }

    /// Only the control that asked for the current tip may dismiss it, so a
    /// sweep's trailing exit can't cancel the tip its neighbour just raised.
    /// The tip stays visible through a short grace window rather than going
    /// dark immediately — see `dismissGrace`.
    func hide(from box: PaneControlAnchorBox) {
        guard owner === box else { return }
        owner = nil
        token &+= 1
        pendingDismiss?.cancel()
        let work = DispatchWorkItem { [weak self] in
            // A neighbour that claimed the tip during the grace set owner
            // again; only an untouched exit actually dismisses.
            guard let self, self.owner == nil else { return }
            self.pendingDismiss = nil
            self.dismiss()
        }
        pendingDismiss = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.dismissGrace, execute: work)
    }

    private func present(_ tip: PaneControlTip, ink: Color, from box: PaneControlAnchorBox) {
        guard let anchor = box.view, let parent = anchor.window else { return }

        let hosting = NSHostingView(rootView: PaneControlTooltipView(
            tip: tip,
            ink: ink,
            surface: GhosttyRuntime.shared.themeBackground
        ))
        // Measured before the window adopts it: an unhosted NSHostingView
        // still reports the fitting size of a fixed-size root, and a zero
        // there would put up an invisible tip.
        let size = hosting.fittingSize
        guard size.width > 0, size.height > 0 else { return }

        let window = self.window ?? makeWindow()
        window.contentView = hosting
        window.setContentSize(size)
        window.invalidateShadow()

        let onScreen = parent.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        window.setFrameOrigin(NSPoint(
            x: (onScreen.midX - size.width / 2).rounded(),
            y: (onScreen.minY - size.height - Self.anchorGap).rounded()
        ))

        if window.parent !== parent {
            window.parent?.removeChildWindow(window)
            parent.addChildWindow(window, ordered: .above)
        }
        if !isVisible {
            window.alphaValue = 0
        }
        isVisible = true
        self.window = window
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            window.animator().alphaValue = 1
        }
    }

    private func dismiss() {
        guard isVisible, let window else { return }
        isVisible = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.1
            window.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            guard let self, !self.isVisible, let window = self.window else { return }
            window.parent?.removeChildWindow(window)
            window.orderOut(nil)
        }
    }

    private func makeWindow() -> NSWindow {
        let window = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.transient, .ignoresCycle]
        return window
    }
}

/// The tooltip itself: the action at full ink, its chord as discrete
/// keycaps beside it. This deliberately departs from SettingsPanelView's
/// ShortcutRow, which lists chords as plain right-aligned glyph text to
/// match System Settings — that is the right call in a settings list, and
/// the wrong one on a chip-sized surface floating over a terminal, where a
/// bare glyph run reads as punctuation rather than as keys. Every color
/// derives from the header's ink and the live Ghostty background, never an
/// app-chrome token or a system material: the tip sits on the terminal's
/// theme, and only the same luminance math the header's ink uses can
/// promise it stays legible there.
private struct PaneControlTooltipView: View {
    let tip: PaneControlTip
    let ink: Color
    let surface: Color

    var body: some View {
        HStack(spacing: 10) {
            Text(tip.title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(ink.opacity(0.92))

            if !tip.keys.isEmpty {
                HStack(spacing: 3) {
                    ForEach(tip.keys, id: \.self) { key in
                        Text(key)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(ink.opacity(0.72))
                            .frame(minWidth: 17, minHeight: 17)
                            // Fill alone — a cap this small reads as a key
                            // from its shape, and a hairline around it only
                            // adds noise at the scale it draws.
                            .background(
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(ink.opacity(0.13))
                            )
                    }
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                // The theme background carries the plate and an ink wash
                // lifts it off the terminal behind it; the hairline only has
                // to catch the edge where the two land close in luminance, so
                // it stays a whisper — the shadow is doing most of the
                // separating.
                .fill(surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(ink.opacity(0.08))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(ink.opacity(0.07), lineWidth: 1)
                )
        )
        .fixedSize()
    }
}

/// The header's inline-rename field: an invisible twin of the draft keeps the
/// field exactly as wide as the typed text — a fixed-width field would shove
/// the directory sideways the moment editing starts — and the trailing space gives
/// the caret room.
private struct PaneRenameField: View {
    let font: Font
    let ink: Color
    let colorScheme: ColorScheme
    @Binding var draftTitle: String
    var focused: FocusState<Bool>.Binding
    let onCommit: () -> Void
    let onCancel: () -> Void

    var body: some View {
        Text(draftTitle + " ")
            .font(font)
            .lineLimit(1)
            .opacity(0)
            .overlay {
                TextField("", text: $draftTitle)
                    .textFieldStyle(.plain)
                    .font(font)
                    .foregroundStyle(ink)
                    .environment(\.colorScheme, colorScheme)
                    .focused(focused)
                    .onSubmit(onCommit)
                    .onExitCommand(perform: onCancel)
            }
    }
}

/// What a sleeping pane shows where its terminal would be: the moon and a
/// quiet wake hint on the pane's theme background. No button — like a
/// sidebar row, focusing the pane is what wakes it, and the whole region
/// is the click target.
struct PaneSleepingView: View {
    let onWake: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "moon.zzz.fill")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)
            Text("Sleeping")
                .font(.system(size: 13, weight: .semibold))
            Text("Click to wake")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture(perform: onWake)
        // Ink keyed to the terminal background's luminance, like the pane
        // headers — the view sits on the Ghostty theme, not app chrome.
        .colorScheme(GhosttyRuntime.shared.terminalColorScheme)
    }
}

/// The per-pane find bar: a field with libghostty's match count, step
/// buttons, and a close button, floating over the terminal's top-trailing
/// corner. libghostty owns the search and the highlights; this only edits
/// the needle. Enter steps forward, ⇧Enter back, Esc closes and hands the
/// keyboard back to the terminal.
struct PaneSearchBar: View {
    @ObservedObject var state: TerminalSearchState
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onClose: () -> Void

    @FocusState private var fieldFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)

            TextField("Find", text: $state.needle)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($fieldFocused)
                .onSubmit(onNext)
                .onKeyPress(.return, phases: .down) { press in
                    guard press.modifiers.contains(.shift) else { return .ignored }
                    onPrevious()
                    return .handled
                }
                .onExitCommand(perform: onClose)

            if !countLabel.isEmpty {
                Text(countLabel)
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }

            Button(action: onPrevious) {
                Image(systemName: "chevron.up")
            }
            .buttonStyle(PaneSearchButtonStyle())
            .disabled(!hasMatches)
            .help("Previous match (⇧↩)")

            Button(action: onNext) {
                Image(systemName: "chevron.down")
            }
            .buttonStyle(PaneSearchButtonStyle())
            .disabled(!hasMatches)
            .help("Next match (↩)")

            Button(action: onClose) {
                Image(systemName: "xmark")
            }
            .buttonStyle(PaneSearchButtonStyle())
            .help("Close (esc)")
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(.regularMaterial)
                .shadow(color: .black.opacity(0.22), radius: 8, y: 2)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(.primary.opacity(0.12), lineWidth: 1)
        }
        // The bar sits on the Ghostty theme, not app chrome: key its
        // material and ink to the terminal background like the headers.
        .colorScheme(GhosttyRuntime.shared.terminalColorScheme)
        .onAppear {
            // A turn later: the hosting view may not be in a window yet.
            DispatchQueue.main.async { fieldFocused = true }
        }
        .onChange(of: state.focusRequest) { _, _ in
            DispatchQueue.main.async { fieldFocused = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Another app's ⌘E while we were in the background.
            state.readPasteboard()
        }
    }

    private var hasMatches: Bool {
        (state.total ?? 0) > 0
    }

    private var countLabel: String {
        guard !state.needle.isEmpty, let total = state.total else { return "" }
        if total == 0 { return "No matches" }
        if let selected = state.selected { return "\(selected + 1) of \(total)" }
        return "\(total)"
    }
}

/// Quiet 22pt icon button for the find bar: dim glyph, a faint disc on hover
/// and press, dimmer still when disabled.
private struct PaneSearchButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.primary.opacity(isEnabled ? (configuration.isPressed ? 0.9 : 0.65) : 0.25))
            .frame(width: 22, height: 22)
            .background(
                Circle().fill(.primary.opacity(configuration.isPressed ? 0.14 : (hovered && isEnabled ? 0.08 : 0)))
            )
            .contentShape(Circle())
            .onHover { hovered = $0 }
    }
}

/// The header's icon slot: the detected process, the moon for a sleeping tab,
/// or the idle terminal. Sized by its caller. Agents keep their full-colour
/// mark; everything else draws in the header's ink.
private struct PaneHeaderBadge: View {
    let process: TabProcess?
    let sleeping: Bool
    let ink: Color

    var body: some View {
        if sleeping {
            // The moon takes the badge slot, matching the sidebar row.
            Image(systemName: "moon.zzz.fill")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(ink.opacity(0.6))
        } else if let process {
            switch process.badge {
            case .agent(let base):
                // Asset variants key off the terminal background, not the
                // system appearance; the header's environment scheme
                // makes the catalog resolve the matching one.
                Image("\(base)48")
                    .resizable()
                    .renderingMode(.original)
                    .aspectRatio(contentMode: .fit)
            case .symbol(let name):
                Image(systemName: name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ink.opacity(0.6))
            case .dot:
                Image("TerminalIdleHeader")
                    .resizable()
                    .renderingMode(.template)
                    .aspectRatio(contentMode: .fit)
                    .foregroundStyle(Color.blue.opacity(0.8))
            }
        } else {
            Image("TerminalIdleHeader")
                .resizable()
                .renderingMode(.template)
                .aspectRatio(contentMode: .fit)
                .foregroundStyle(ink.opacity(0.5))
        }
    }
}
