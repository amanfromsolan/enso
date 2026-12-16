import Foundation

/// Trims the user's top `window-padding-y` in Enso. In Ghostty it keeps text
/// off the window's edge; here the pane header is already that space, so the
/// two added up to an empty row that scrolled text vanished behind.
///
/// Everything else about the user's config stands, the bottom padding
/// included. libghostty can't report padding values, so this reads the one
/// key from the same files, in the same order. Finding nothing changes
/// nothing: Ghostty's own default is already small.
nonisolated enum GhosttyTopPadding {
    /// Up to this many points is close enough to leave alone.
    private static let smallEnough = 4

    /// The config lines to load after the user's own, or nil when the top
    /// padding is already small enough.
    static func override(files: [URL] = defaultFiles) -> String? {
        guard let value = lastValue(in: files) else { return nil }
        let sides = value.split(separator: ",", omittingEmptySubsequences: false)
            .map { UInt32($0.trimmingCharacters(in: .whitespaces)) }
        guard (1...2).contains(sides.count), let userTop = sides[0], let bottom = sides[sides.count - 1],
              userTop > smallEnough else { return nil }
        // Balancing would split the total padding between top and bottom
        // again.
        return """
        window-padding-y = 0,\(bottom)
        window-padding-balance = false

        """
    }

    /// The last `window-padding-y` set, following `config-file` includes.
    /// Ghostty loads includes after the files that name them.
    private static func lastValue(in files: [URL]) -> String? {
        var queue = files
        var seen: Set<String> = []
        var value: String?
        while !queue.isEmpty {
            let file = queue.removeFirst()
            guard seen.insert(file.standardizedFileURL.path).inserted,
                  let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for line in text.split(whereSeparator: \.isNewline) {
                let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                guard parts.count == 2 else { continue }
                let setting = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                switch parts[0] {
                case "window-padding-y":
                    // Empty resets the key to Ghostty's default.
                    value = setting.isEmpty ? nil : setting
                case "config-file":
                    // A leading ? marks an optional include.
                    let path = (setting.hasPrefix("?") ? String(setting.dropFirst()) : setting)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    guard !path.isEmpty else { continue }
                    queue.append(URL(
                        fileURLWithPath: (path as NSString).expandingTildeInPath,
                        relativeTo: file.deletingLastPathComponent()
                    ))
                default:
                    break
                }
            }
        }
        return value
    }

    private static var defaultFiles: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? home.appendingPathComponent(".config", isDirectory: true)
        let folders = [
            xdg.appendingPathComponent("ghostty", isDirectory: true),
            home.appendingPathComponent("Library/Application Support/com.mitchellh.ghostty", isDirectory: true),
        ]
        return folders.flatMap { [$0.appendingPathComponent("config"), $0.appendingPathComponent("config.ghostty")] }
    }
}
