import AppKit
import SwiftUI
import UniformTypeIdentifiers

// The sidebar's chrome: the name line (space name and its menu, then filter,
// New Terminal and Add Folder) and the foot (the spaces' icons, and New Space
// while the pointer is there). Plain line icons, nothing painted behind them.

enum SidebarViewMode: String {
    case folders
    case active
}

/// Every number the chrome is laid out from, window-relative unless noted.
/// The lights, the sidebar button and the terminal's top bar centre on
/// y = 26; the name line below them centres on y = 64.
enum SidebarChromeMetrics {
    /// Lines the space name up with the rows' content below it.
    static let nameLeading: CGFloat = 19
    /// The name's padding inside its hover shape, which lines up with the
    /// rows' selection shape: their same 9pt inset.
    static let namePadding: CGFloat = 9
    static let nameHeight: CGFloat = 28
    static let nameRowTop: CGFloat = 48
    static let nameRowHeight: CGFloat = 32
    /// The last button's trailing edge, in from the sidebar's.
    static let nameRowTrailing: CGFloat = 10
    static let buttonSize: CGFloat = 28
    /// Where the pager starts, and the height of the window-drag band.
    static let topClearance: CGFloat = 82

    /// The foot's hover area, which the rows' clicks and drags stop above.
    static let footerHeight: CGFloat = 40
    static let footerRowHeight: CGFloat = 28
    static let footerBottomInset: CGFloat = 10
    /// The list's fade above the window's bottom edge: gone below the first,
    /// whole above the second.
    static let listFadeEnd: CGFloat = 32
    static let listFadeStart: CGFloat = 48
}

/// How the spaces' icons share the foot with New Space.
struct SidebarFootLayout: Equatable {
    static let plusSize: CGFloat = 24
    static let plusTrailing: CGFloat = 12
    /// New Space and its gutter, kept free on both sides so the centred
    /// icons never move when it appears.
    private static let plusRoom: CGFloat = 38
    private static let edge: CGFloat = 6

    let cell: CGFloat
    let rowWidth: CGFloat
    let contentWidth: CGFloat
    /// The icons need the plus's room, so it sits a line higher.
    let isPlusLifted: Bool

    var overflows: Bool { contentWidth > rowWidth }
    var plusBottom: CGFloat { isPlusLifted ? 36 : 12 }

    init(sidebarWidth: CGFloat, count: Int) {
        let count = CGFloat(max(count, 1))
        let beside = sidebarWidth - 2 * Self.plusRoom
        // Even widths, so each icon stays on whole points.
        cell = min(30, max(24, 2 * (beside / count / 2).rounded(.down)))
        contentWidth = count * cell
        isPlusLifted = contentWidth > beside
        rowWidth = min(contentWidth, sidebarWidth - 2 * Self.edge)
    }
}

extension View {
    /// The system's edge effect would add a second fade to the spaces' own.
    @ViewBuilder
    fileprivate func hidesScrollEdgeEffect() -> some View {
        if #available(macOS 26, *) {
            scrollEdgeEffectHidden(true, for: .all)
        } else {
            self
        }
    }

    /// The chrome buttons' keyboard focus ring, in place of the system's.
    fileprivate func sidebarFocusRing(_ isFocused: Bool, cornerRadius: CGFloat = 7) -> some View {
        focusEffectDisabled()
            .overlay {
                if isFocused {
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .strokeBorder(Color.accentColor.opacity(0.75), lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
    }
}

/// The sidebar's one "selected" look, worn by the active tab: a near-solid, slightly translucent chip with a
/// hairline rim lit across its middle and fading toward both ends, over a
/// soft wide shadow. Plain fills rather than system glass, so it draws the
/// same on every macOS version.
struct RaisedChip<S: InsettableShape>: View {
    let shape: S
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.spaceTone) private var tone

    var body: some View {
        let light = colorScheme == .light
        let dark = !light
        // A space's tone tints the chip and its rim and shadows; the rim keeps
        // its lit-middle gradient (the ends at the same fraction of the
        // middle as today's white rim).
        let rimEnd = tone.color(
            ToneStyle(neutral: .white(light: 0.5, dark: 0.03), role: .chipRim, lightAlpha: 0.5, darkAlpha: 0.125),
            dark: dark
        )
        let rimMiddle = tone.color(ToneStyle(neutral: .white(light: 1, dark: 0.24), role: .chipRim), dark: dark)
        shape
            .fill(Tone.chip)
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        stops: [
                            .init(color: rimEnd, location: 0),
                            .init(color: rimMiddle, location: 0.5),
                            .init(color: rimEnd, location: 1),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    lineWidth: 0.5
                )
            )
            .shadow(color: tone.color(Tone.chipShadowNear, dark: dark), radius: 0.5, x: 0, y: 0.5)
            // The diffused lift. Stronger in light mode, where a white chip
            // on pale glass has little else to separate it.
            .shadow(
                color: tone.color(Tone.chipShadowFar, dark: dark),
                radius: light ? 8 : 6,
                x: 0,
                y: light ? 3 : 2
            )
    }
}

private struct SidebarAttentionDot: View {
    var body: some View {
        Circle()
            .fill(Color.orange)
            .frame(width: 6, height: 6)
            .allowsHitTesting(false)
    }
}

/// The inactive-window dim.
private struct SidebarInactiveDim: ViewModifier {
    let isInactive: Bool

    func body(content: Content) -> some View {
        content
            .saturation(isInactive ? 0 : 1)
            .opacity(isInactive ? 0.6 : 1)
    }
}

// MARK: - Top line

/// The name line: the active space's name with its menu, then filter, New
/// Terminal and Add Folder. Only the controls take clicks; everything else
/// falls through to the window-drag band underneath.
struct SidebarTopBar: View {
    @ObservedObject var store: TerminalSessionStore
    let isWindowInactive: Bool
    let onSelectSpace: (SidebarSpace.ID) -> Void
    let onEditSpace: (SidebarSpace) -> Void
    let onCreateSpace: () -> Void

    @ObservedObject private var addFolder = AddFolderCenter.shared
    @State private var menu = SidebarSpaceMenu()
    @State private var isHovered = false
    @State private var renamingSpaceID: SidebarSpace.ID?
    @State private var draftName = ""
    @FocusState private var nameFocused: Bool
    @FocusState private var labelFocused: Bool

    var body: some View {
        HStack(spacing: 0) {
            if renamingSpaceID != nil {
                renameField
                    .padding(.leading, SidebarChromeMetrics.namePadding)
                    .padding(.trailing, 6)
            } else {
                nameLabel
                Spacer(minLength: 0)
            }
            buttons
        }
        .frame(height: SidebarChromeMetrics.nameRowHeight)
        .padding(.leading, SidebarChromeMetrics.nameLeading - SidebarChromeMetrics.namePadding)
        .padding(.trailing, SidebarChromeMetrics.nameRowTrailing)
        .padding(.top, SidebarChromeMetrics.nameRowTop)
        // A rename belongs to the space it started on; a swipe away ends it.
        .onChange(of: store.activeSpaceID) { _, _ in
            commitRename()
        }
    }

    private var buttons: some View {
        let isFiltering = store.sidebarViewMode == .active
        return HStack(spacing: 0) {
            SidebarLineButton(
                icon: "Filter16",
                help: isFiltering ? "Show all" : "Show active only",
                isOn: isFiltering,
                hasAttention: space.sessions.contains { $0.status == .attention }
            ) {
                store.sidebarViewMode = isFiltering ? .folders : .active
            }
            .accessibilityAddTraits(isFiltering ? .isSelected : [])

            SidebarLineButton(icon: "TerminalPlus16", help: "New Terminal (⌘N)", label: "New Terminal") {
                store.createLooseSession()
            }

            SidebarLineButton(icon: "FolderPlus16", help: "Add Folder…", isLit: addFolder.isOpen) {
                addFolder.toggle()
            }
        }
        .fixedSize()
        .modifier(SidebarInactiveDim(isInactive: isWindowInactive))
    }

    private var space: SidebarSpace { store.activeSpace }

    /// A click opens the space menu right away. Hovering shows the rows'
    /// rounded shape, in ink, so it darkens on light and lightens on dark.
    private var nameLabel: some View {
        Button(action: openMenu) {
            Text(space.name)
                .font(Self.nameFont)
                .foregroundStyle(Tone.text(0.95))
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, SidebarChromeMetrics.namePadding)
                .frame(height: SidebarChromeMetrics.nameHeight)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(Tone.ink(isHovered ? 0.08 : 0))
                )
                .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .focused($labelFocused)
        .sidebarFocusRing(labelFocused)
        .background(SidebarSpaceMenuAnchor(menu: menu))
        .onHover { isHovered = $0 }
        .modifier(SidebarInactiveDim(isInactive: isWindowInactive))
        .help("Space menu")
        .accessibilityLabel(space.name)
        .accessibilityHint("Opens the space menu")
    }

    private static let nameFont = Font.system(size: 15, weight: .semibold)

    private var renameField: some View {
        TextField("", text: $draftName)
            .textFieldStyle(.plain)
            .font(Self.nameFont)
            .foregroundStyle(Tone.text(1))
            .focused($nameFocused)
            .onSubmit {
                commitRename()
                restoreTerminalFocus()
            }
            .onExitCommand {
                renamingSpaceID = nil
                restoreTerminalFocus()
            }
            .onChange(of: nameFocused) { _, focused in
                if !focused {
                    commitRename()
                }
            }
            .background(RenameClickAway(active: true) {
                commitRename()
            })
    }

    // MARK: Menu

    private func openMenu() {
        menu.present(menuEntries)
    }

    private var menuEntries: [SidebarSpaceMenu.Entry] {
        let current = space
        var entries: [SidebarSpaceMenu.Entry] = store.spaces.map { other in
            .item(title: other.name, isChecked: other.id == current.id) {
                onSelectSpace(other.id)
            }
        }
        entries.append(.separator)
        entries.append(.item(title: "New Space…", symbol: "plus", action: onCreateSpace))
        entries.append(.item(title: "Rename", symbol: "pencil") {
            beginRename()
        })
        entries.append(.item(title: "Edit Space…", symbol: "pencil.and.outline") {
            onEditSpace(current)
        })
        if !current.allFolders.isEmpty {
            let allCollapsed = current.allFolders.allSatisfy { store.collapsedFolderIDs.contains($0.id) }
            entries.append(.item(
                title: allCollapsed ? "Expand All Folders" : "Collapse All Folders",
                image: NSImage(named: allCollapsed ? "ExpandFolders" : "CollapseFolders")
            ) {
                if allCollapsed {
                    store.expandAllFolders(inSpace: current.id)
                } else {
                    store.collapseAllFolders(inSpace: current.id)
                }
            })
        }
        entries.append(.separator)
        entries.append(.item(title: "Delete Space", symbol: "trash", isEnabled: store.spaces.count > 1) {
            CloseConfirmation.deleteSpace(store, current.id)
        })
        return entries
    }

    // MARK: Rename

    private func beginRename() {
        draftName = space.name
        renamingSpaceID = space.id
        nameFocused = true
    }

    private func commitRename() {
        guard let id = renamingSpaceID else { return }
        renamingSpaceID = nil
        store.renameSpace(id, to: draftName)
    }

    /// Ending a rename leaves first responder parked nowhere, so Return
    /// stops reaching the shell; hand the keyboard back to the terminal.
    private func restoreTerminalFocus() {
        GhosttySurfaceManager.shared.restoreFocus(to: store.selection)
    }
}

/// The space menu as a real NSMenu popped from the label: SwiftUI's `Menu`
/// styles impose their own label metrics. Same shape as PaneHeaderMenu.
@MainActor
final class SidebarSpaceMenu {
    enum Entry {
        case entry(title: String, image: NSImage?, isChecked: Bool, isEnabled: Bool, action: () -> Void)
        case submenu(title: String, image: NSImage?, entries: [Entry])
        case separator

        static func item(
            title: String,
            symbol: String? = nil,
            image: NSImage? = nil,
            isChecked: Bool = false,
            isEnabled: Bool = true,
            action: @escaping () -> Void
        ) -> Entry {
            let resolved = image ?? symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            return .entry(title: title, image: resolved, isChecked: isChecked, isEnabled: isEnabled, action: action)
        }
    }

    weak var anchor: NSView?

    func present(_ entries: [Entry]) {
        guard let anchor else { return }
        let menu = Self.makeMenu(entries)
        let gap: CGFloat = 6
        let origin = NSPoint(x: 0, y: anchor.isFlipped ? anchor.bounds.maxY + gap : -gap)
        menu.popUp(positioning: nil, at: origin, in: anchor)
    }

    private static func makeMenu(_ entries: [Entry]) -> NSMenu {
        let menu = NSMenu()
        // Our own enablement, not the responder chain's guesswork.
        menu.autoenablesItems = false
        for entry in entries {
            switch entry {
            case .separator:
                menu.addItem(.separator())
            case .entry(let title, let image, let isChecked, let isEnabled, let action):
                let item = ActionItem(title: title, handler: action)
                item.image = image
                item.state = isChecked ? .on : .off
                item.isEnabled = isEnabled
                menu.addItem(item)
            case .submenu(let title, let image, let children):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.image = image
                item.submenu = makeMenu(children)
                menu.addItem(item)
            }
        }
        return menu
    }

    /// NSMenuItem carries a target/action pair, not a closure.
    private final class ActionItem: NSMenuItem {
        private let handler: () -> Void

        init(title: String, handler: @escaping () -> Void) {
            self.handler = handler
            super.init(title: title, action: #selector(fire), keyEquivalent: "")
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

/// The AppKit view the space menu drops from. Never takes a click.
private struct SidebarSpaceMenuAnchor: NSViewRepresentable {
    let menu: SidebarSpaceMenu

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

/// One of the name line's icons: a 16pt line drawing in a 28pt square.
private struct SidebarLineButton: View {
    let icon: String
    let help: String
    var label: String?
    /// Switched on (the filter): full ink over a wash, the same drawing.
    var isOn = false
    /// Showing something of its own (the open popover): held in its hover.
    var isLit = false
    var hasAttention = false
    let action: () -> Void

    @State private var isHovered = false
    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action) {
            Image(icon)
                .renderingMode(.template)
                .foregroundStyle(Tone.text(isOn || isLit || isHovered ? 0.95 : 0.75))
                .frame(width: SidebarChromeMetrics.buttonSize, height: SidebarChromeMetrics.buttonSize)
                .overlay {
                    if hasAttention {
                        SidebarAttentionDot().offset(x: 9, y: -7)
                    }
                }
        }
        .buttonStyle(WashStyle(wash: isOn ? 0.12 : isLit || isHovered ? 0.06 : 0))
        .focused($isFocused)
        .sidebarFocusRing(isFocused)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(label ?? help)
        .accessibilityValue(hasAttention ? "Needs attention" : "")
    }

    private struct WashStyle: ButtonStyle {
        let wash: Double

        func makeBody(configuration: Configuration) -> some View {
            let shape = RoundedRectangle(cornerRadius: 7)
            configuration.label
                .background(shape.fill(Tone.ink(wash + (configuration.isPressed ? 0.06 : 0))))
                .contentShape(shape)
        }
    }
}

// MARK: - Foot

/// The spaces' icons, centred, with New Space at the trailing edge while the
/// pointer is over the foot or the keyboard is in it. An overlay on the
/// sidebar; the list fades out above it.
struct SidebarFooter: View {
    @ObservedObject var store: TerminalSessionStore
    let isWindowInactive: Bool
    let onSelect: (SidebarSpace.ID) -> Void
    let onEdit: (SidebarSpace) -> Void
    let onCreate: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isPlusHovered = false
    @State private var hasSpaceFocus = false
    @FocusState private var isPlusFocused: Bool

    private var showsPlus: Bool { isHovered || isPlusHovered || hasSpaceFocus || isPlusFocused }

    var body: some View {
        let layout = SidebarFootLayout(sidebarWidth: store.sidebarWidth, count: store.spaces.count)
        ZStack(alignment: .bottom) {
            ZStack(alignment: .bottom) {
                Color.clear.contentShape(Rectangle())
                SpaceIcons(
                    store: store,
                    layout: layout,
                    hasFocus: $hasSpaceFocus,
                    onSelect: onSelect,
                    onEdit: onEdit
                )
                .padding(.bottom, SidebarChromeMetrics.footerBottomInset)
            }
            .frame(height: SidebarChromeMetrics.footerHeight)
            .onHover { isHovered = $0 }

            newSpace
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.trailing, SidebarFootLayout.plusTrailing)
                .padding(.bottom, layout.plusBottom)
        }
        .modifier(SidebarInactiveDim(isInactive: isWindowInactive))
    }

    private var newSpace: some View {
        Button(action: onCreate) {
            Image(systemName: "plus")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Tone.text(isPlusHovered ? 0.9 : 0.55))
                .frame(width: SidebarFootLayout.plusSize, height: SidebarFootLayout.plusSize)
                .background(RoundedRectangle(cornerRadius: 4).fill(Tone.ink(isPlusHovered ? 0.06 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($isPlusFocused)
        .sidebarFocusRing(isPlusFocused, cornerRadius: 4)
        .onHover { isPlusHovered = $0 }
        .help("New Space (or swipe past the last space)")
        .accessibilityLabel("New Space")
        .opacity(showsPlus ? 1 : 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: showsPlus)
    }
}

/// One cell per space. When they don't fit they scroll sideways, with soft
/// ends and the current space kept in view. Spaces reorder by dragging, and
/// a tab or folder dropped on one moves there.
private struct SpaceIcons: View {
    @ObservedObject var store: TerminalSessionStore
    let layout: SidebarFootLayout
    @Binding var hasFocus: Bool
    let onSelect: (SidebarSpace.ID) -> Void
    let onEdit: (SidebarSpace) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Written only while the icons actually scroll.
    @State private var scrollOffset: CGFloat = 0
    @State private var hoveredID: SidebarSpace.ID?
    @FocusState private var focusedID: SidebarSpace.ID?
    /// The insertion index a hovered space drag would commit to, or nil when
    /// nothing droppable is hovered (including the dragged cell's own slot).
    @State private var dropIndex: Int?
    /// The space a hovered tab or folder drag would move to.
    @State private var dropSpaceID: SidebarSpace.ID?
    /// When a drag near an end last scrolled a step.
    @State private var lastDragStep: CFTimeInterval = 0

    private static let fadeLength: CGFloat = 4
    private static let dragStepZone: CGFloat = 14
    private static let dragStepInterval: CFTimeInterval = 0.35

    private var width: CGFloat { layout.rowWidth }
    private var overflows: Bool { layout.overflows }
    private var maxOffset: CGFloat { max(0, layout.contentWidth - width) }

    private var fadesLeading: Bool { overflows && scrollOffset > 0.5 }
    private var fadesTrailing: Bool { overflows && scrollOffset < maxOffset - 0.5 }

    var body: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .leading) {
                icons
                    .mask(fadeMask)
                scrolledOutAttention
                dropIndicator
            }
            .frame(width: width, height: SidebarChromeMetrics.footerRowHeight)
            .contentShape(Rectangle())
            .onDrop(of: [.text], delegate: SidebarSpaceDropDelegate(
                onUpdate: { handleDragUpdate(at: $0, proxy: proxy) },
                onExited: { clearDropFeedback() },
                onPerform: { performDrop($0) }
            ))
            .onChange(of: store.activeSpaceID) { _, _ in
                reveal(store.activeSpaceID, proxy, animated: true)
            }
            .onChange(of: overflows) { _, _ in
                reveal(store.activeSpaceID, proxy, animated: false)
            }
            .onChange(of: focusedID) { _, focused in
                hasFocus = focused != nil
                if let focused { reveal(focused, proxy, animated: true) }
            }
            .onAppear {
                // The scroll view has no size to scroll within until the
                // pass after this one.
                DispatchQueue.main.async {
                    reveal(store.activeSpaceID, proxy, animated: false)
                }
            }
        }
    }

    // MARK: Layers

    private var icons: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(store.spaces) { space in
                    cell(for: space)
                        .id(space.id)
                }
            }
            .frame(height: SidebarChromeMetrics.footerRowHeight)
            // Keyed to the order, not wrapped around the store mutation: the
            // reorder must stay un-animated store-wide (see performDrop), so
            // only the foot slides its cells.
            .animation(.spring(duration: 0.32, bounce: 0.12), value: store.spaces.map(\.id))
        }
        .scrollDisabled(!overflows)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .hidesScrollEdgeEffect()
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.contentOffset.x + geometry.contentInsets.leading
        } action: { _, offset in
            scrollOffset = offset
        }
    }

    private func cell(for space: SidebarSpace) -> some View {
        let spaceIndex = store.spaces.firstIndex(where: { $0.id == space.id })
        let isActive = store.activeSpaceID == space.id
        let hasAttention = space.sessions.contains { $0.status == .attention }
        let isDropTarget = dropSpaceID == space.id
        return Button {
            onSelect(space.id)
        } label: {
            SpaceFootMark(
                space: space,
                isCurrent: isActive,
                isLit: isDropTarget || hoveredID == space.id || focusedID == space.id
            )
            .frame(width: layout.cell, height: SidebarChromeMetrics.footerRowHeight)
            .background {
                if isDropTarget {
                    RoundedRectangle(cornerRadius: 7).fill(Tone.accent(0.22))
                }
            }
            .overlay {
                if hasAttention {
                    SidebarAttentionDot().offset(x: 9, y: -7)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(SpacePressStyle())
        .focused($focusedID, equals: space.id)
        .sidebarFocusRing(focusedID == space.id)
        .onHover { hovering in
            if hovering {
                hoveredID = space.id
            } else if hoveredID == space.id {
                hoveredID = nil
            }
        }
        .help(space.name)
        .accessibilityLabel(hasAttention ? "\(space.name), needs attention" : space.name)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .contextMenu {
            Button("New Terminal in This Space", systemImage: "plus") {
                store.createSession(inSpace: space.id)
            }
            Divider()
            Button("Edit Space…", systemImage: "pencil") {
                onEdit(space)
            }
            // Reordering is otherwise drag-only. moveSpace takes an
            // insertion index in the current array: one before to go left,
            // two after to land one to the right.
            Button("Move Left", systemImage: "arrow.left") {
                if let index = spaceIndex { store.moveSpace(space.id, toIndex: index - 1) }
            }
            .disabled((spaceIndex ?? 0) == 0)
            Button("Move Right", systemImage: "arrow.right") {
                if let index = spaceIndex { store.moveSpace(space.id, toIndex: index + 2) }
            }
            .disabled((spaceIndex ?? store.spaces.count - 1) >= store.spaces.count - 1)
            Divider()
            Button("Delete Space", systemImage: "trash") {
                CloseConfirmation.deleteSpace(store, space.id)
            }
            .disabled(store.spaces.count == 1)
        }
        .onDrag {
            let payload = SidebarDragPayload.space(space.id)
            store.activeSidebarDrag = payload
            return NSItemProvider(object: payload.stringValue as NSString)
        } preview: {
            SpaceIndicatorIcon(icon: space.icon, isActive: true, size: 18, surface: .sidebar(isCurrent: isActive))
                .frame(width: 24, height: 24)
        }
    }

    /// Soft edges on the icons only, on an end with something beyond it.
    private var fadeMask: some View {
        let fade = min(Self.fadeLength / max(width, 1), 0.5)
        return LinearGradient(
            stops: [
                .init(color: fadesLeading ? .clear : .black, location: 0),
                .init(color: .black, location: fade),
                .init(color: .black, location: 1 - fade),
                .init(color: fadesTrailing ? .clear : .black, location: 1),
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    /// Attention mustn't vanish with the cell that carries it: a space
    /// scrolled out wears its dot on the row's edge instead.
    @ViewBuilder
    private var scrolledOutAttention: some View {
        if overflows {
            let centres = store.spaces.enumerated().compactMap { index, space -> CGFloat? in
                guard space.sessions.contains(where: { $0.status == .attention }) else { return nil }
                return (CGFloat(index) + 0.5) * layout.cell - scrollOffset
            }
            ZStack {
                if centres.contains(where: { $0 < 0 }) {
                    SidebarAttentionDot()
                        .padding(.leading, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if centres.contains(where: { $0 > width }) {
                    SidebarAttentionDot()
                        .padding(.trailing, 4)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .offset(y: -7)
            .allowsHitTesting(false)
        }
    }

    /// The insertion indicator: a short vertical line on the seam between
    /// cells, the sidebar's drop line turned upright. Static on purpose.
    @ViewBuilder
    private var dropIndicator: some View {
        if let dropIndex {
            let x = min(max(CGFloat(dropIndex) * layout.cell - scrollOffset, 1), width - 1)
            RoundedRectangle(cornerRadius: 1)
                .fill(Tone.accent())
                .frame(width: 2, height: 16)
                .offset(x: x - 1)
                .allowsHitTesting(false)
        }
    }

    // MARK: Keeping a space in view

    private func reveal(_ id: SidebarSpace.ID, _ proxy: ScrollViewProxy, animated: Bool) {
        guard overflows else { return }
        if animated, !reduceMotion {
            withAnimation(.spring(duration: 0.14, bounce: 0)) {
                proxy.scrollTo(id, anchor: .center)
            }
        } else {
            proxy.scrollTo(id, anchor: .center)
        }
    }

    // MARK: Drops

    private func clearDropFeedback() {
        dropIndex = nil
        dropSpaceID = nil
    }

    private func handleDragUpdate(at location: CGPoint, proxy: ScrollViewProxy) -> Bool {
        clearDropFeedback()
        switch store.activeSidebarDrag {
        case .space(let draggedID):
            stepScrollIfAtEdge(location.x, proxy: proxy)
            // How many cells sit with their midpoint left of the pointer.
            let raw = ((location.x + scrollOffset) / layout.cell).rounded()
            let index = min(max(Int(raw), 0), store.spaces.count)
            // The dragged cell's own slot: a drop would change nothing, so
            // show nothing — but it isn't a forbidden position either.
            if let from = store.spaces.firstIndex(where: { $0.id == draggedID }),
               index == from || index == from + 1 {
                return true
            }
            dropIndex = index
            return true
        case .tabs(let ids):
            stepScrollIfAtEdge(location.x, proxy: proxy)
            return aim(at: location.x) { space in
                !ids.allSatisfy { id in space.sessions.contains { $0.id == id } }
            }
        case .folder(let folderID):
            stepScrollIfAtEdge(location.x, proxy: proxy)
            return aim(at: location.x) { $0.pinnedItems.firstFolder(folderID) == nil }
        case nil:
            return false
        }
    }

    /// Targets the space under the pointer, if dropping there moves anything.
    private func aim(at x: CGFloat, accepts: (SidebarSpace) -> Bool) -> Bool {
        let index = Int(((x + scrollOffset) / layout.cell).rounded(.down))
        guard store.spaces.indices.contains(index), accepts(store.spaces[index]) else { return false }
        dropSpaceID = store.spaces[index].id
        return true
    }

    /// A drag resting on an end brings the next cell in, one at a time.
    private func stepScrollIfAtEdge(_ x: CGFloat, proxy: ScrollViewProxy) {
        guard overflows else { return }
        let now = CACurrentMediaTime()
        guard now - lastDragStep >= Self.dragStepInterval else { return }
        let target: (index: Int, anchor: UnitPoint)
        if x < Self.dragStepZone, fadesLeading {
            let firstWhole = Int((scrollOffset / layout.cell).rounded(.up))
            target = (firstWhole - 1, .leading)
        } else if x > width - Self.dragStepZone, fadesTrailing {
            let lastWhole = Int(((scrollOffset + width) / layout.cell).rounded(.down)) - 1
            target = (lastWhole + 1, .trailing)
        } else {
            return
        }
        guard store.spaces.indices.contains(target.index) else { return }
        lastDragStep = now
        withAnimation(.easeOut(duration: 0.2)) {
            proxy.scrollTo(store.spaces[target.index].id, anchor: target.anchor)
        }
    }

    private func performDrop(_ info: DropInfo) -> Bool {
        let index = dropIndex
        let target = dropSpaceID
        clearDropFeedback()
        // The own-slot release reports handled even though it's a no-op:
        // returning false would fly the drag image back to its origin.
        guard index != nil || target != nil else { return true }
        store.activeSidebarDrag = nil
        let providers = info.itemProviders(for: [.text])
        guard !providers.isEmpty else { return true }
        Task { @MainActor in
            var items: [String] = []
            for provider in providers {
                if let item = await provider.sidebarDragString() {
                    items.append(item)
                }
            }
            switch SidebarDragPayload.decode(items: items) {
            case .space(let spaceID):
                // No withAnimation: the pager derives its offset from the
                // active space's index, so an animated reorder sweeps
                // neighboring space pages through the tab list above.
                // Un-animated, the offset jumps while the same page stays on
                // screen — invisible — and the keyed animation slides the
                // cells on its own.
                if let index { store.moveSpace(spaceID, toIndex: index) }
            case .tabs(let ids):
                // The same move as the rows' Move to Space.
                guard let target else { return }
                store.moveToEnd(Set(ids), ofSpace: target)
                store.finishSidebarMove()
            case .folder(let folderID):
                guard let target else { return }
                store.moveFolder(folderID, toSpace: target)
                // The drag collapsed it; the page it left won't reopen it.
                store.restoreFolderExpansionAfterDrag(folderID)
                store.finishSidebarMove()
            case nil:
                break
            }
        }
        return true
    }
}

/// A space's mark in the foot: the current one in full ink, the others faint
/// until pointed at, when they take their own space's colour. Two drawings
/// that crossfade, because a tone style resolves per frame and can't animate.
private struct SpaceFootMark: View {
    let space: SidebarSpace
    let isCurrent: Bool
    let isLit: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var strong: AnyShapeStyle {
        if isCurrent { return AnyShapeStyle(Tone.text(0.95)) }
        return space.colour.isNone ? AnyShapeStyle(Tone.text(0.82)) : AnyShapeStyle(SpaceCellStyle(colour: space.colour))
    }

    private var isEmoji: Bool {
        if case .emoji = space.icon { return true }
        return false
    }

    var body: some View {
        let shown = isCurrent || isLit
        ZStack {
            SpaceIndicatorIcon(icon: space.icon, isActive: false, surface: .sidebar(isCurrent: isCurrent), ink: AnyShapeStyle(Tone.text(0.4)))
                // Only an emoji has colours of its own to take away.
                .saturation(isEmoji ? 0 : 1)
                .opacity(shown ? 0 : 1)
            SpaceIndicatorIcon(icon: space.icon, isActive: true, surface: .sidebar(isCurrent: isCurrent), ink: strong)
                .opacity(shown ? 1 : 0)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: shown)
    }
}

private struct SpacePressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.88 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
