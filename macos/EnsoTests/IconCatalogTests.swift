import AppKit
import SwiftUI
import Testing
@testable import Enso

/// The space-icon picker leans on two bundled JSON catalogs. If either fails
/// to decode the picker silently falls back to a tiny inline list, so these
/// guard that the real resources ship and parse.
@MainActor
struct IconCatalogTests {
    private let catalog = IconCatalog.load()

    @Test func bundledSymbolsDecode() {
        // 185 curated symbols in the file; well past the 16-item fallback.
        #expect(catalog.symbols.count > 100)
        // The first entry is the dot stand-in.
        #expect(catalog.symbols.first?.symbol == "circle.fill")
    }

    @Test func bundledEmojiDecode() {
        #expect(catalog.emoji.count > 1000)
        #expect(catalog.emojiCategories.first == "Smileys & Emotion")
        // Every emoji lands in exactly one of the ordered categories.
        #expect(catalog.emojiByCategory.keys.count == catalog.emojiCategories.count)
    }

    @Test func firstIconTileIsTheDotNotCircleFill() {
        // Picking the first Icons tile must persist `.dot`, never the
        // `circle.fill` stand-in it's drawn from.
        #expect(catalog.iconTiles.first?.icon == .dot)
    }

    @Test func shuffleDrawsFromSymbolsAndEmoji() {
        // Every drawn icon but the dot, plus every emoji outside the Flags
        // category.
        let nonFlagEmoji = catalog.emoji.filter { $0.category != "Flags" }
        let expected = (catalog.iconTiles.count - 1) + nonFlagEmoji.count
        #expect(catalog.shuffleChoices.count == expected)
        #expect(!catalog.shuffleChoices.contains(.dot))
    }

    @Test func drawnSpaceIconsShipFilledOnly() throws {
        let library = try #require(catalog.spaceIcons)
        #expect(library.icons.count == 189)
        #expect(catalog.iconTiles.count == 189)
        for entry in library.icons {
            #expect(NSImage(named: entry.outline) == nil, "\(entry.outline)")
            #expect(NSImage(named: entry.filled) != nil, "\(entry.filled)")
        }
    }

    @Test func retiredNamesShowAsTheirReplacementWithoutBeingOffered() throws {
        for (old, new) in [("network", "globe"), ("bookmark.fill", "bookmark"), ("heart.fill", "heart")] {
            #expect(catalog.spaceIconEntry(for: .symbol(old))?.id == new)
            #expect(catalog.showsSame(.symbol(old), .symbol(new)))
            #expect(!catalog.iconTiles.contains { $0.icon == .symbol(old) })
            #expect(!catalog.shuffleChoices.contains(.symbol(old)))
        }
        #expect(catalog.spaceIconEntry(for: .dot)?.id == "circle.fill")
        #expect(catalog.spaceIconEntry(for: .symbol("not.a.real.symbol")) == nil)
        #expect(catalog.spaceIconEntry(for: .emoji("🌱")) == nil)
        #expect(!catalog.showsSame(.dot, .symbol("globe")))
    }

    @Test func lineActionIconsShip() {
        for name in [
            "LineSearch16", "LineFolderTab16", "LineAutoRename16", "LineSettings16", "LineRename16",
            "LineDuplicate16", "LineSplitRight16", "LineSplitDown16", "LinePin16", "LineSleep16",
            "LineWake16", "LineClose16", "LineCloseOtherTabs16", "LineCopy16", "LineFinder16",
            "LineNewSpace16", "LineTheme16", "LineAppearance16", "LineUpdates16", "LineNews16",
        ] {
            #expect(NSImage(named: name) != nil, "\(name)")
        }
    }

    @Test func shortcutKeyIconsShip() {
        #expect(ShortcutKeyIcon.assets.count == 6)
        for name in ShortcutKeyIcon.assets.values {
            #expect(NSImage(named: name) != nil, "\(name)")
        }
    }

    @Test func svgPathReadsTheDrawingsCommands() {
        let path = SVGPath.path("M58 51H37q-7 0-7-7V21l2 2.5ZM1.5 7.25h13")
        #expect(path.boundingRect == CGRect(x: 1.5, y: 7.25, width: 56.5, height: 43.75))
        #expect(SVGPath.path("M10 10h4v-.5.5").currentPoint == CGPoint(x: 14, y: 10))
    }

    @Test func everySurfaceIsFilled() throws {
        let entry = try #require(catalog.spaceIconEntry(for: .symbol("globe")))
        #expect(entry.asset(for: .picker) == entry.filled)
        #expect(entry.asset(for: .editor) == entry.filled)
        #expect(entry.asset(for: .sidebar(isCurrent: false)) == entry.filled)
        #expect(entry.asset(for: .sidebar(isCurrent: true)) == entry.filled)
        #expect(entry.asset(for: .commandK) == entry.filled)
    }

    @Test func shuffleExcludesFlagEmoji() {
        let flagIcons = Set(
            catalog.emoji
                .filter { $0.category == "Flags" }
                .map { SidebarSpace.Icon.emoji($0.emoji) }
        )
        #expect(!flagIcons.isEmpty)
        #expect(catalog.shuffleChoices.allSatisfy { !flagIcons.contains($0) })
    }
}
