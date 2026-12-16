import AppKit
import SwiftUI

/// One row of a pane header's folder menu. A subfolder is its own row, one
/// level deeper.
struct FolderMenuRow: Equatable {
    let folder: TerminalFolder
    let depth: Int
}

extension SidebarSpace {
    /// Every folder in visual order, parents before their subfolders.
    var folderMenuRows: [FolderMenuRow] {
        func rows(_ items: [SidebarPinnedItem], depth: Int) -> [FolderMenuRow] {
            items.flatMap { item -> [FolderMenuRow] in
                guard case .folder(let folder) = item else { return [] }
                return [FolderMenuRow(folder: folder, depth: depth)] + rows(folder.items, depth: depth + 1)
            }
        }
        return rows(pinnedItems, depth: 0)
    }
}

extension TerminalSessionStore {
    /// The folder's own tabs as the sidebar shows them: a split counts once,
    /// and a subfolder's tabs count there.
    func tabCount(in folder: TerminalFolder) -> Int {
        Set(folder.sessions.map { splitContainer(containing: $0.id)?.id ?? $0.id }).count
    }

    /// Goes to the folder's most recently used tab, or starts one if it has
    /// none.
    func open(_ folder: TerminalFolder, inSpace spaceID: SidebarSpace.ID) {
        let members = Set(folder.sessions.map(\.id))
        if let target = recencyOrderedSessions(inSpace: spaceID).first(where: { members.contains($0.id) }) {
            reveal(target.id)
        } else {
            createSession(inFolder: folder.id)
        }
    }
}

/// The pane header's leading control: the tab's folder, and a menu to switch
/// to another. A tab outside any folder draws nothing here. Observes the store itself, because a folder rename or a tab
/// moving between folders changes nothing in the session the header is
/// rebuilt from.
struct PaneFolderPicker: View {
    @ObservedObject var store: TerminalSessionStore
    let sessionID: TerminalSession.ID
    /// Icon and chevron only, for a narrow pane.
    let compact: Bool
    let maxWidth: CGFloat
    let ink: PaneHeaderInk

    @StateObject private var menu = PaneHeaderMenu()
    @State private var isHovered = false

    var body: some View {
        if let space = store.spaces.first(where: { $0.sessions.contains { $0.id == sessionID } }),
           let current = space.folder(containing: sessionID) {
            HStack(spacing: 0) {
                HugWidth(max: maxWidth) {
                    Button {
                        menu.present(items: items(current: current, in: space), gap: 5)
                    } label: {
                        label(current)
                    }
                    .buttonStyle(FolderButtonStyle(ink: ink, isLit: isHovered || menu.isOpen))
                    .onHover { isHovered = $0 }
                    .background(PaneHeaderMenuAnchor(menu: menu))
                    .help("Switch folder: \(current.title)")
                    .accessibilityLabel("\(current.title), switch folder")
                }

                Rectangle()
                    .fill(ink.line)
                    .frame(width: 1, height: 14)
                    .padding(.horizontal, 10)
            }
            // The button's own inset hangs outside the header's margin, so
            // the icon lines up with it.
            .padding(.leading, -FolderButtonStyle.inset)
        }
    }

    private func label(_ folder: TerminalFolder) -> some View {
        HStack(spacing: 5) {
            Image("FolderOpen16")
                .resizable()
                .renderingMode(.template)
                .aspectRatio(contentMode: .fit)
                .foregroundStyle(ink.secondary)
                .frame(width: 18, height: 18)
            if !compact {
                Text(folder.title)
                    .font(PaletteFont.paneTitle)
                    .foregroundStyle(ink.primary)
                    .lineLimit(1)
            }
            PaneHeaderGlyph.chevronDown
                .stroke(ink.secondary, style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
                .frame(width: 13, height: 13)
        }
    }

    private func items(current: TerminalFolder, in space: SidebarSpace) -> [PaneHeaderMenu.Item] {
        space.folderMenuRows.map { row in
            let folder = row.folder
            let count = store.tabCount(in: folder)
            return PaneHeaderMenu.Item(
                title: folder.title,
                image: Self.menuImage(folder.id == current.id ? "FolderOpen16" : "FolderClosed16"),
                isChecked: folder.id == current.id,
                indentation: row.depth,
                badge: count > 0 ? NSMenuItemBadge(count: count) : NSMenuItemBadge(string: "New Terminal")
            ) {
                store.open(folder, inSpace: space.id)
            }
        } + [
            .separator,
            PaneHeaderMenu.Item(title: "New Terminal in \(current.title)", symbol: "plus") {
                store.createSession(inFolder: current.id)
            },
        ]
    }

    private static func menuImage(_ name: String) -> NSImage? {
        let image = NSImage(named: name)?.copy() as? NSImage
        image?.isTemplate = true
        return image
    }
}

private struct FolderButtonStyle: ButtonStyle {
    static let inset: CGFloat = 6

    let ink: PaneHeaderInk
    let isLit: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, Self.inset)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(configuration.isPressed ? ink.pressed : isLit ? ink.hover : .clear)
            )
            .contentShape(Rectangle())
    }
}

/// Caps its content's width without claiming the cap: short content keeps
/// its own width. `.frame(maxWidth:)` would take every point up to the
/// maximum and push the next item away.
struct HugWidth: Layout {
    let max: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = min(proposal.width ?? max, max)
        return subviews.first?.sizeThatFits(ProposedViewSize(width: width, height: proposal.height)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}
