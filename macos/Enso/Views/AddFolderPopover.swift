import AppKit
import Combine
import SwiftUI

/// Add Folder: a small palette beside the sidebar that makes a folder, takes
/// one from Finder or brings back an archived one. Built like CommandCenter:
/// this owns the query, the rows and the keyboard, the view only draws them.
@MainActor
final class AddFolderCenter: ObservableObject {
    static let shared = AddFolderCenter()

    enum Action: Equatable {
        case newFolder
        case chooseFromFinder
        case restore(TerminalFolder.ID)
    }

    struct Row: Identifiable, Equatable {
        let action: Action
        let title: String
        var path: String?

        var id: String {
            switch action {
            case .newFolder: "new"
            case .chooseFromFinder: "finder"
            case .restore(let id): id.uuidString
            }
        }

        var isArchived: Bool {
            if case .restore = action { return true }
            return false
        }
    }

    @Published private(set) var isOpen = false
    @Published var query = "" {
        didSet { if query != oldValue { rebuild() } }
    }
    @Published private(set) var rows: [Row] = []
    @Published var highlightedIndex = 0

    /// What's typed, without the spaces around it.
    var name: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private weak var store: TerminalSessionStore?
    // Freed from deinit, which is nonisolated under strict concurrency.
    nonisolated(unsafe) private var monitor: Any?
    /// KeyDowns swallowed here whose keyUp hasn't arrived yet; see
    /// CommandCenter, which keeps its monitor alive for the same reason.
    private var swallowedKeyCodes = Set<UInt16>()

    init() {}

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    func attach(to store: TerminalSessionStore) {
        self.store = store
    }

    func toggle() {
        isOpen ? close() : open()
    }

    func open() {
        guard store != nil, !isOpen else { return }
        CommandCenter.shared.close()
        query = ""
        rebuild()
        isOpen = true
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                self?.handleKey(event) ?? event
            }
        }
    }

    /// `restoringFocus: false` when something else is about to take the
    /// keyboard (the ⌘T palette), which a late terminal grab would undo.
    func close(restoringFocus: Bool = true) {
        guard isOpen else { return }
        isOpen = false
        removeMonitorWhenDrained()
        guard restoringFocus else { return }
        // A turn later, like CommandCenter.close: the selection may be about
        // to change, and the search field still has to let go.
        let store = store
        DispatchQueue.main.async {
            GhosttySurfaceManager.shared.restoreFocus(to: store?.selection)
        }
    }

    // MARK: - Actions

    func perform(_ action: Action) {
        guard let store else { return }
        let name = name
        close()
        switch action {
        case .newFolder where name.isEmpty:
            // Naming it takes the keyboard, so let the terminal have it first.
            Self.afterFocusSettles { store.createFolder() }
        case .newFolder:
            store.createFolder(title: name)
        case .chooseFromFinder:
            chooseFromFinder()
        case .restore(let id):
            store.restoreFolder(id)
        }
    }

    /// Runs once a closing palette has handed the keyboard back to the
    /// terminal, for work that then moves it somewhere else.
    static func afterFocusSettles(_ work: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            MainActor.assumeIsolated { work() }
        }
    }

    private func chooseFromFinder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Add Folder"
        let finish: (NSApplication.ModalResponse) -> Void = { [weak store] response in
            MainActor.assumeIsolated {
                guard let store else { return }
                if response == .OK, let url = panel.url {
                    store.openFolder(forDirectory: url.path)
                }
                GhosttySurfaceManager.shared.restoreFocus(to: store.selection)
            }
        }
        if let window = NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            panel.begin(completionHandler: finish)
        }
    }

    // MARK: - Keyboard

    func handleKey(_ event: NSEvent) -> NSEvent? {
        if event.type == .keyUp {
            guard swallowedKeyCodes.remove(event.keyCode) != nil else { return event }
            removeMonitorWhenDrained()
            return nil
        }
        guard isOpen else { return event }
        // Before the action, which may close the popover: the drain check
        // has to count this key.
        swallowedKeyCodes.insert(event.keyCode)
        guard handleKeyDown(event) else {
            swallowedKeyCodes.remove(event.keyCode)
            return event
        }
        return nil
    }

    private func removeMonitorWhenDrained() {
        guard !isOpen, swallowedKeyCodes.isEmpty, let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
    }

    /// Whether the key was the popover's. The rest go on to the field.
    private func handleKeyDown(_ event: NSEvent) -> Bool {
        // An input method composing text owns its arrows, Return and Esc.
        if let editor = event.window?.firstResponder as? NSTextView, editor.hasMarkedText() { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        switch event.keyCode {
        case 53: // esc
            close()
        case 125: // down
            moveHighlight(1)
        case 126: // up
            moveHighlight(-1)
        case 36, 76: // return / keypad enter
            if modifiers == .command {
                perform(.chooseFromFinder)
            } else if rows.indices.contains(highlightedIndex) {
                perform(rows[highlightedIndex].action)
            }
        case 48 where modifiers.isSubset(of: .shift): // tab stays in the field
            break
        default:
            guard modifiers == [.command, .shift],
                  event.charactersIgnoringModifiers?.lowercased() == "n" else { return false }
            perform(.newFolder)
        }
        return true
    }

    private func moveHighlight(_ delta: Int) {
        guard !rows.isEmpty else { return }
        highlightedIndex = (highlightedIndex + delta + rows.count) % rows.count
    }

    // MARK: - Rows

    private func rebuild() {
        let name = name
        let archived = ArchivedFolderSearch.matches(name, in: store?.activeSpace.archivedFolders ?? [])
            .map { Row(action: .restore($0.folder.id), title: $0.folder.title, path: $0.path) }
        let making = [
            Row(action: .newFolder, title: name.isEmpty ? "New Folder" : "New Folder “\(name)”"),
            Row(action: .chooseFromFinder, title: "Choose from Finder…"),
        ]
        rows = name.isEmpty ? making + archived : archived + making
        highlightedIndex = 0
    }
}

/// Finding an archived folder by its name or its path.
nonisolated enum ArchivedFolderSearch {
    struct Match {
        let folder: TerminalFolder
        /// What the row shows: the path's last two levels, or all of it when
        /// the path is what matched.
        let path: String?
    }

    /// Every word must be in the name or the path. Exact names come first,
    /// then names that start with the query, other name matches and path
    /// matches, each in the order given. An empty query matches everything.
    static func matches(
        _ query: String, in folders: [TerminalFolder], home: String = NSHomeDirectory()
    ) -> [Match] {
        let query = folded(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !query.isEmpty else {
            return folders.map { Match(folder: $0, path: $0.lastWorkingDirectory.map { short($0, home: home) }) }
        }
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        var ranked: [[Match]] = [[], [], [], []]
        for folder in folders {
            let name = folded(folder.title)
            let location = folder.lastWorkingDirectory
            // From ~, so the user's own name doesn't match every folder,
            // unless the search is for a path from the root.
            let path = location.map { query.hasPrefix("/") ? expanded($0, home: home) : abbreviated($0, home: home) }
            let searched = path.map(folded) ?? ""
            guard words.allSatisfy({ name.contains($0) || searched.contains($0) }) else { continue }
            let byPath = !words.allSatisfy { name.contains($0) }
            let rank = name == query ? 0 : name.hasPrefix(query) ? 1 : byPath ? 3 : 2
            ranked[rank].append(Match(folder: folder, path: byPath ? path : location.map { short($0, home: home) }))
        }
        return ranked.flatMap { $0 }
    }

    private static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private static func expanded(_ path: String, home: String) -> String {
        path == "~" ? home : path.hasPrefix("~/") ? home + path.dropFirst() : path
    }

    private static func abbreviated(_ path: String, home: String) -> String {
        let path = expanded(path, home: home)
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    private static func short(_ path: String, home: String) -> String {
        let path = abbreviated(path, home: home)
        let levels = path.split(separator: "/")
        return levels.count > 2 ? levels.suffix(2).joined(separator: "/") : path
    }
}

// MARK: - View

/// The card and its arrow, whose tip is this view's leading edge. Appears at
/// once, with no opening animation, and is as tall as what it lists.
struct AddFolderPopover: View {
    @ObservedObject var center: AddFolderCenter

    @FocusState private var searchFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    private var secondaryFont: Font {
        PaletteFont.secondary(Font.Weight.regular.bumped(for: colorScheme))
    }

    var body: some View {
        VStack(spacing: 0) {
            searchRow
            Rectangle()
                .fill(Theme.ink.opacity(0.06))
                .frame(height: 1)
            list
        }
        .padding(.leading, AddFolderCard.arrowWidth)
        .clipShape(AddFolderCard())
        .background(AddFolderCardBackground())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Add Folder")
        .onAppear {
            // A beat later so focus wins over the terminal, which is first
            // responder when the popover opens.
            DispatchQueue.main.async { searchFocused = true }
        }
    }

    private var searchRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(Theme.text(0.4))
            TextField("Open or create a folder…", text: $center.query)
                .textFieldStyle(.plain)
                .font(PaletteFont.input(Font.Weight.regular.bumped(for: colorScheme)))
                .foregroundStyle(Theme.text(0.92))
                .focused($searchFocused)
                // Backstop for an Esc the monitor didn't consume; see
                // CommandCenterView.
                .onExitCommand { center.close() }
        }
        .padding(.horizontal, 20)
        .frame(height: 48)
    }

    /// As tall as its rows or message, and scrolling only once that is more
    /// than the room it was given.
    private var list: some View {
        ViewThatFits(in: .vertical) {
            listContent
                .padding(.bottom, 6)
            ScrollViewReader { proxy in
                ScrollView {
                    listContent
                }
                // Insets the viewport itself, so a row scrolled to the bottom
                // isn't flush with the card's edge.
                .padding(.bottom, 6)
                .onChange(of: center.highlightedIndex) { _, index in
                    guard center.rows.indices.contains(index) else { return }
                    proxy.scrollTo(center.rows[index].id)
                }
            }
        }
    }

    private var listContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(center.rows.enumerated()), id: \.element.id) { index, row in
                let previous = index > 0 ? center.rows[index - 1] : nil
                if row.isArchived, previous?.isArchived != true {
                    heading(isFirst: index == 0)
                } else if !row.isArchived, previous?.isArchived == true {
                    Color.clear.frame(height: 10)
                }
                rowView(row, at: index)
                    .id(row.id)
            }
            if !center.rows.contains(where: \.isArchived) {
                heading(isFirst: false)
                AddFolderMessage(kind: center.name.isEmpty ? .emptyArchive : .noMatches)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func heading(isFirst: Bool) -> some View {
        Text("Recently Archived")
            .font(secondaryFont)
            .tracking(PaletteFont.tracking)
            .foregroundStyle(Theme.text(0.38))
            .padding(.leading, 12)
            .padding(.top, isFirst ? 6 : 14)
            .padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
    }

    private func rowView(_ row: AddFolderCenter.Row, at index: Int) -> some View {
        let icon: String
        let keys: [String]
        switch row.action {
        case .newFolder: (icon, keys) = ("FolderPlus16", ["⇧", "⌘", "N"])
        case .chooseFromFinder: (icon, keys) = ("Pointer16", ["⌘", "↩"])
        case .restore: (icon, keys) = ("FolderLineClosed16", [])
        }
        let isHighlighted = index == center.highlightedIndex
        return PaletteRowView(
            icon: .line(icon),
            title: row.title,
            detail: row.path,
            keys: keys,
            isHighlighted: isHighlighted
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering { center.highlightedIndex = index }
        }
        .onTapGesture { center.perform(row.action) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([row.title, row.path].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(isHighlighted ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { center.perform(row.action) }
    }
}

/// What Recently Archived shows when it has no rows: nothing archived yet,
/// or nothing that matches what's typed.
private struct AddFolderMessage: View {
    enum Kind {
        case emptyArchive
        case noMatches
    }

    let kind: Kind

    var body: some View {
        VStack(spacing: 0) {
            switch kind {
            case .emptyArchive:
                TiltedRowsArt()
                    .padding(.bottom, 16)
            case .noMatches:
                SearchFolderArt()
                    .padding(.bottom, 18)
            }
            Text(kind == .emptyArchive ? "Nothing archived yet" : "No matching folders")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Theme.text(0.85))
            BalancedLines {
                Text(
                    kind == .emptyArchive
                        ? "You can restore archived folders and their tabs from here."
                        : "Try a different name or path"
                )
                .font(.system(size: 13))
                .lineSpacing(2)
                .foregroundStyle(Theme.text(0.6))
                .multilineTextAlignment(.center)
            }
            .frame(maxWidth: 290)
            .padding(.top, 5)
        }
        .padding(.top, 22)
        .padding(.horizontal, 12)
        .padding(.bottom, 44)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

/// Wraps its text into lines of about the same length: the narrowest width
/// that takes no more lines than the full width does.
private struct BalancedLines: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let text = subviews.first else { return .zero }
        let full = text.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        var narrow: CGFloat = 0
        var wide = full.width
        while wide - narrow > 1 {
            let middle = (narrow + wide) / 2
            if text.sizeThatFits(ProposedViewSize(width: middle, height: nil)).height > full.height {
                narrow = middle
            } else {
                wide = middle
            }
        }
        return text.sizeThatFits(ProposedViewSize(width: wide.rounded(.up), height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top,
            proposal: ProposedViewSize(width: bounds.width, height: nil)
        )
    }
}

/// Three folder rows leaning back, the middle one with the archive button.
private struct TiltedRowsArt: View {
    @Environment(\.colorScheme) private var colorScheme

    private static let size = CGSize(width: 184, height: 108)
    private static let folder = SVGPath.path(
        "M3.75 13.5Q1.5 13.5 1.5 11.25V4.75Q1.5 2.5 3.75 2.5H5.5Q6.5 2.5 7.1 3.2L7.6 3.8Q8.2 4.5 9.2 4.5H12.25"
            + "Q14.5 4.5 14.5 6.75V11.25Q14.5 13.5 12.25 13.5ZM1.5 7.25h13"
    )
    private static let archive = SVGPath.path(
        "M2.7 5.5V11.9Q2.7 13.5 4.3 13.5H11.7Q13.3 13.5 13.3 11.9V5.5M6.5 8H9.5"
    )
    private static let line = StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round)

    /// perspective(280) rotateY(-17°) rotateX(14°) rotateZ(-1°) scale(0.94),
    /// about the drawing's centre.
    private static let tilt: ProjectionTransform = {
        var tilt = CATransform3DIdentity
        tilt.m34 = -1 / 280
        tilt = CATransform3DRotate(tilt, -17 * .pi / 180, 0, 1, 0)
        tilt = CATransform3DRotate(tilt, 14 * .pi / 180, 1, 0, 0)
        tilt = CATransform3DRotate(tilt, -1 * .pi / 180, 0, 0, 1)
        tilt = CATransform3DScale(tilt, 0.94, 0.94, 1)
        let toCentre = CATransform3DMakeTranslation(-size.width / 2, -size.height / 2, 0)
        let back = CATransform3DMakeTranslation(size.width / 2, size.height / 2, 0)
        return ProjectionTransform(CATransform3DConcat(CATransform3DConcat(toCentre, tilt), back))
    }()

    var body: some View {
        let dark = colorScheme == .dark
        let ink = dark ? Color(white: 0.4) : Theme.text(0.38)
        let quiet = (dark ? Color(white: 0.2) : Color(white: 20 / 255, opacity: 0.32)).opacity(0.72)
        Canvas { context, _ in
            func folder(_ x: CGFloat, _ y: CGFloat, _ colour: Color) {
                // The outline sits half a point left and one up in its box.
                let placed = Self.folder.offsetBy(dx: x - 0.5, dy: y - 1)
                context.stroke(placed, with: .color(colour), style: Self.line)
            }
            func bar(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ colour: Color) {
                let rect = CGRect(x: x, y: y, width: width, height: 6)
                context.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(colour))
            }
            folder(37, 19, quiet)
            bar(60, 23, 52, quiet)
            folder(37, 73, quiet)
            bar(60, 77, 37, quiet)
            context.fill(
                Path(roundedRect: CGRect(x: 28, y: 38, width: 128, height: 30), cornerRadius: 7),
                with: .color(dark ? Color(white: 25 / 255) : Theme.ink.opacity(0.08))
            )
            folder(37, 46, ink)
            bar(60, 50, 42, ink.opacity(0.62))
            var button = Path(roundedRect: CGRect(x: 1.5, y: 2.5, width: 13, height: 3), cornerRadius: 1)
            button.addPath(Self.archive)
            context.stroke(button.offsetBy(dx: 131, dy: 45), with: .color(Theme.text(0.9)), style: Self.line)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .projectionEffect(Self.tilt)
        .accessibilityHidden(true)
    }
}

/// A dashed folder with a magnifying glass over its corner.
private struct SearchFolderArt: View {
    @Environment(\.colorScheme) private var colorScheme

    /// The drawing is 120 × 72 and shown at 84 × 50.4.
    private static let scale: CGFloat = 0.7
    private static let folder = SVGPath.path(
        "M58 51H37q-7 0-7-7V21q0-7 7-7h10q3 0 5 2.5l2 2.5q2 2.5 5 2.5h13q7 0 7 7V30"
    )

    var body: some View {
        let dark = colorScheme == .dark
        // Opaque, so the lens and handle are one shade where they meet.
        let glass = Color(white: dark ? 0.6 : 36 / 255)
        let dashes = Color(white: dark ? 0.6 : 80 / 255).opacity(0.48)
        Canvas { context, _ in
            context.scaleBy(x: Self.scale, y: Self.scale)
            context.stroke(
                Self.folder, with: .color(dashes),
                style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round, dash: [5, 5])
            )
            context.stroke(
                Path(ellipseIn: CGRect(x: 62.5, y: 34.5, width: 23, height: 23)), with: .color(glass),
                style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
            )
            var handle = Path()
            handle.move(to: CGPoint(x: 82.5, y: 54.5))
            handle.addLine(to: CGPoint(x: 90, y: 62))
            context.stroke(handle, with: .color(glass), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
        }
        .frame(width: 120 * Self.scale, height: 72 * Self.scale)
        .accessibilityHidden(true)
    }
}

/// The few SVG path commands the drawings above use: M L H V Q Z, in
/// capitals or small letters.
nonisolated enum SVGPath {
    static func path(_ data: String) -> Path {
        var path = Path()
        var command: Character = "M"
        var numbers: [CGFloat] = []
        var point = CGPoint.zero
        var start = CGPoint.zero

        func flush() {
            let relative = command.isLowercase
            func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                relative ? CGPoint(x: point.x + x, y: point.y + y) : CGPoint(x: x, y: y)
            }
            var rest = numbers[...]
            var isFirst = true
            switch command {
            case "M", "m":
                while rest.count >= 2 {
                    point = at(rest[rest.startIndex], rest[rest.startIndex + 1])
                    if isFirst {
                        path.move(to: point)
                        start = point
                    } else {
                        path.addLine(to: point)
                    }
                    isFirst = false
                    rest = rest.dropFirst(2)
                }
            case "L", "l":
                while rest.count >= 2 {
                    point = at(rest[rest.startIndex], rest[rest.startIndex + 1])
                    path.addLine(to: point)
                    rest = rest.dropFirst(2)
                }
            case "H", "h":
                for x in rest {
                    point.x = relative ? point.x + x : x
                    path.addLine(to: point)
                }
            case "V", "v":
                for y in rest {
                    point.y = relative ? point.y + y : y
                    path.addLine(to: point)
                }
            case "Q", "q":
                while rest.count >= 4 {
                    let control = at(rest[rest.startIndex], rest[rest.startIndex + 1])
                    point = at(rest[rest.startIndex + 2], rest[rest.startIndex + 3])
                    path.addQuadCurve(to: point, control: control)
                    rest = rest.dropFirst(4)
                }
            case "Z", "z":
                path.closeSubpath()
                point = start
            default:
                break
            }
            numbers = []
        }

        var number = ""
        func endNumber() {
            if let value = Double(number) { numbers.append(CGFloat(value)) }
            number = ""
        }
        for character in data {
            if character.isLetter {
                endNumber()
                flush()
                command = character
            } else if character == "-" || (character == "." && number.contains(".")) {
                endNumber()
                number = String(character)
            } else if character.isNumber || character == "." {
                number.append(character)
            } else {
                endNumber()
            }
        }
        endNumber()
        flush()
        return path
    }
}

/// The card and its arrow as one outline, so one line can go around both.
nonisolated struct AddFolderCard: Shape {
    static let arrowWidth: CGFloat = 10
    /// The arrow's tip, down from the top: the search row's middle.
    static let arrowCentre: CGFloat = 24
    static let cornerRadius: CGFloat = 13

    func path(in rect: CGRect) -> Path {
        let left = rect.minX + Self.arrowWidth
        let radius = Self.cornerRadius
        let top = rect.minY + Self.arrowCentre - 11
        func arrow(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x, y: top + y) }

        var path = Path()
        path.move(to: CGPoint(x: left + radius, y: rect.minY))
        path.addArc(
            tangent1End: CGPoint(x: rect.maxX, y: rect.minY), tangent2End: CGPoint(x: rect.maxX, y: rect.maxY),
            radius: radius
        )
        path.addArc(
            tangent1End: CGPoint(x: rect.maxX, y: rect.maxY), tangent2End: CGPoint(x: left, y: rect.maxY),
            radius: radius
        )
        path.addArc(
            tangent1End: CGPoint(x: left, y: rect.maxY), tangent2End: CGPoint(x: left, y: rect.minY),
            radius: radius
        )
        path.addLine(to: arrow(10, 22))
        path.addCurve(to: arrow(6, 15.62), control1: arrow(10, 18.48), control2: arrow(8, 17.16))
        path.addLine(to: arrow(1.6, 13))
        path.addQuadCurve(to: arrow(1.6, 9), control: arrow(0, 11))
        path.addLine(to: arrow(6, 6.38))
        path.addCurve(to: arrow(10, 0), control1: arrow(8, 4.84), control2: arrow(10, 3.52))
        path.addArc(
            tangent1End: CGPoint(x: left, y: rect.minY), tangent2End: CGPoint(x: left + radius, y: rect.minY),
            radius: radius
        )
        path.closeSubpath()
        return path
    }

    /// The outline for AppKit, in two pieces that each look the same upside
    /// down: inside SwiftUI an effect view turns its mask over, which put a
    /// single outline's arrow at the bottom.
    static let cardMask: NSImage = {
        let side = cornerRadius * 2 + 1
        let image = mask(NSSize(width: side, height: side)) {
            CGPath(roundedRect: $0, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        }
        image.capInsets = NSEdgeInsets(top: cornerRadius, left: cornerRadius, bottom: cornerRadius, right: cornerRadius)
        image.resizingMode = .stretch
        return image
    }()

    static let arrowSize = NSSize(width: arrowWidth, height: 22)
    static let arrowMask = mask(arrowSize) { _ in
        // The arrow's own corner of a card big enough to have one.
        let top = arrowCentre - arrowSize.height / 2
        return AddFolderCard().path(in: CGRect(x: 0, y: -top, width: 100, height: 100)).cgPath
    }

    private static func mask(_ size: NSSize, _ path: @escaping (CGRect) -> CGPath) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.addPath(path(rect))
            context.setFillColor(.black)
            context.fillPath()
            return true
        }
    }
}

/// The ⌘T palette's blur and fill in the popover's outline, without its ring.
private struct AddFolderCardBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = AddFolderCard()
        let dark = colorScheme == .dark
        ZStack(alignment: .topLeading) {
            PaletteBlurBackdrop(maskImage: AddFolderCard.arrowMask)
                .frame(width: AddFolderCard.arrowSize.width, height: AddFolderCard.arrowSize.height)
                .padding(.top, AddFolderCard.arrowCentre - AddFolderCard.arrowSize.height / 2)
            PaletteBlurBackdrop(maskImage: AddFolderCard.cardMask)
                .padding(.leading, AddFolderCard.arrowWidth)
        }
            .overlay(shape.fill(LinearGradient(
                colors: [Theme.paletteCardTop, Theme.paletteCardBottom], startPoint: .top, endPoint: .bottom
            )))
            // One point inside the outline: the outer half is clipped off.
            .overlay(shape.stroke(Theme.ink.opacity(0.18), lineWidth: 2).clipShape(shape))
            .background(
                // Only what falls outside the card: it's translucent.
                shape.fill(.black)
                    .shadow(color: .black.opacity(dark ? 0.3 : 0.1), radius: 2, y: 2)
                    .shadow(color: .black.opacity(dark ? 0.45 : 0.22), radius: 18, y: 12)
                    .overlay(shape.fill(.black).blendMode(.destinationOut))
                    .compositingGroup()
            )
    }
}
