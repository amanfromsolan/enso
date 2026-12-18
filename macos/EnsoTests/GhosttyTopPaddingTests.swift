import Foundation
import Testing
@testable import Enso

struct GhosttyTopPaddingTests {
    /// Writes each config into one folder and returns the files in order.
    private func files(_ configs: [(name: String, text: String)]) throws -> [URL] {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("GhosttyTopPadding-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try configs.map { config in
            let url = folder.appendingPathComponent(config.name)
            try config.text.write(to: url, atomically: true, encoding: .utf8)
            return url
        }
    }

    @Test func trimsTheTopAndKeepsTheBottom() throws {
        let both = try files([("config", "font-size = 14\nwindow-padding-y = 24\n")])
        #expect(GhosttyTopPadding.override(files: both)?.contains("window-padding-y = 0,24\n") == true)
        let split = try files([("config", "window-padding-y = 20, 10")])
        #expect(GhosttyTopPadding.override(files: split)?.contains("window-padding-y = 0,10\n") == true)
    }

    @Test func leavesSmallOrMissingPaddingAlone() throws {
        for text in ["", "window-padding-y = 2", "window-padding-y = 4,30", "# window-padding-y = 24", "window-padding-y = wide",
                     "window-padding-y = 24\nwindow-padding-y ="] {
            #expect(GhosttyTopPadding.override(files: try files([("config", text)])) == nil)
        }
    }

    @Test func laterFilesAndIncludesWin() throws {
        let later = try files([("config", "window-padding-y = 24"), ("config.ghostty", "window-padding-y = 2")])
        #expect(GhosttyTopPadding.override(files: later) == nil)

        // The include loads after the file that names it, wherever the line is.
        let included = try files([
            ("config", "config-file = ?\"extra\"\nwindow-padding-y = 2"), ("extra", "window-padding-y = 30,12"),
        ])
        #expect(GhosttyTopPadding.override(files: [included[0]])?.contains("window-padding-y = 0,12\n") == true)
    }
}
