import AppKit
import UniformTypeIdentifiers

nonisolated struct TerminalDrop: Sendable {
    var directory = URL.cachesDirectory.appending(path: "Enso/Drops")

    @MainActor
    func text(from pasteboard: NSPasteboard) throws -> String? {
        // A file can also advertise public.url. Read its NSURL first to keep
        // the access macOS gives the recipient of the drag.
        if let files = pasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !files.isEmpty {
            return try files.map { file in
                let url = try stage(file, fallback: files.count == 1 ? pasteboard : nil)
                return shellEscape(url.path)
            }.joined(separator: " ")
        }
        if let string = pasteboard.string(forType: .URL) {
            if let url = URL(string: string), url.isFileURL {
                return try shellEscape(stage(url, fallback: pasteboard).path)
            }
            return shellEscape(string)
        }
        return pasteboard.string(forType: .string)
    }

    // The floating screenshot belongs to screencaptureui. Enso Server and
    // its shells don't inherit the app's access to it. Write just the bytes
    // to a fresh file before returning from performDragOperation.
    @MainActor
    private func stage(_ file: URL, fallback: NSPasteboard?) throws -> URL {
        let parent = file.deletingLastPathComponent()
        guard parent.lastPathComponent.hasPrefix("NSIRD_screencaptureui_"),
              parent.deletingLastPathComponent().lastPathComponent == "TemporaryItems",
              let type = UTType(filenameExtension: file.pathExtension),
              type.conforms(to: .image) || type == .pdf else { return file }

        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }

        let bytes: Data
        let ext: String
        do {
            bytes = try Data(contentsOf: file)
            ext = file.pathExtension
        } catch {
            // Only use an alternate representation of the same item.
            if let png = fallback?.data(forType: .png) {
                bytes = png
            } else if let tiff = fallback?.data(forType: .tiff),
                      let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                bytes = png
            } else {
                throw error
            }
            ext = "png"
        }

        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let copy = directory.appending(path: "Screenshot-\(UUID()).\(ext)")
        try bytes.write(to: copy, options: .atomic)
        return copy
    }

    func removeExpiredCopies(now: Date = .now) {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        guard let files = try? fm.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys)
        ) else { return }
        for file in files where file.lastPathComponent.hasPrefix("Screenshot-") {
            guard let values = try? file.resourceValues(forKeys: keys),
                  values.isRegularFile == true, let modified = values.contentModificationDate,
                  now.timeIntervalSince(modified) >= 24 * 60 * 60 else { continue }
            try? fm.removeItem(at: file)
        }
    }

    private func shellEscape(_ str: String) -> String {
        var result = str
        for char in "\\ ()[]{}<>\"'`!#$&;|*?\t" {
            result = result.replacingOccurrences(of: String(char), with: "\\\(char)")
        }
        return result
    }
}
