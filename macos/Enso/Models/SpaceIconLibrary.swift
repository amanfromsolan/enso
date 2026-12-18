import Foundation

/// Add to the macOS target with space-icons.json. Load once, outside the view body.
struct SpaceIconLibrary: Sendable {
    enum Surface {
        case picker, editor, sidebar(isCurrent: Bool), commandK
    }

    struct Entry: Decodable, Identifiable, Sendable {
        let id, label, group: String
        let keywords: [String]
        let width, height: Double
        let filled, outline: String

        var searchText: String {
            ([id, label] + keywords).joined(separator: " ").lowercased()
        }

        /// Spaces wear the filled drawing everywhere. `outline` names a
        /// drawing the design kit has and the app doesn't ship.
        func asset(for surface: Surface) -> String {
            filled
        }
    }

    private struct Manifest: Decodable {
        let grid: Double
        let dot: String
        let replacements: [String: String]
        let icons: [Entry]
    }

    enum CatalogError: Error { case missingResource, invalidCatalog }

    let grid: Double
    let dot: String
    let icons: [Entry]
    private let byID: [String: Entry]
    private let replacements: [String: String]

    init(bundle: Bundle = .main) throws {
        guard let url = bundle.url(forResource: "space-icons", withExtension: "json") else {
            throw CatalogError.missingResource
        }
        try self.init(data: Data(contentsOf: url))
    }

    init(data: Data) throws {
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        var index: [String: Entry] = [:]
        for entry in manifest.icons {
            guard index[entry.id] == nil, entry.width > 0, entry.height > 0 else {
                throw CatalogError.invalidCatalog
            }
            index[entry.id] = entry
        }
        guard manifest.grid > 0, manifest.icons.first?.id == manifest.dot,
              manifest.replacements.allSatisfy({ index[$0.key] == nil && index[$0.value] != nil }) else {
            throw CatalogError.invalidCatalog
        }
        grid = manifest.grid
        dot = manifest.dot
        icons = manifest.icons
        replacements = manifest.replacements
        byID = index
    }

    /// Resolve for display, selection comparisons and shuffle exclusion only.
    func entry(for storedID: String) -> Entry? {
        byID[replacements[storedID] ?? storedID]
    }
}
