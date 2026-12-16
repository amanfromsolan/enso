import AppKit
import Testing
@testable import Enso

@MainActor
struct TerminalDropTests {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private var drop: TerminalDrop { TerminalDrop(directory: root.appending(path: "Drops")) }
    private var thumbnail: URL {
        root.appending(path: "TemporaryItems/NSIRD_screencaptureui_123456/Screenshot 1.png")
    }

    @Test func screenshotSurvivesRemovalAndRepeatedDrops() throws {
        let fm = FileManager.default
        let board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            try? fm.removeItem(at: root)
        }
        try fm.createDirectory(at: thumbnail.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("first".utf8).write(to: thumbnail)
        let item = NSPasteboardItem()
        item.setString(thumbnail.absoluteString, forType: .fileURL)
        item.setString(thumbnail.absoluteString, forType: .URL)
        board.writeObjects([item])
        let first = try #require(try drop.text(from: board))
        try Data("second".utf8).write(to: thumbnail)
        let second = try #require(try drop.text(from: board))
        try fm.removeItem(at: thumbnail)
        #expect(first != second)
        #expect(try Data(contentsOf: URL(filePath: first)) == Data("first".utf8))
        #expect(try Data(contentsOf: URL(filePath: second)) == Data("second".utf8))

        try fm.setAttributes([.modificationDate: Date.now.addingTimeInterval(-90000)], ofItemAtPath: first)
        drop.removeExpiredCopies()
        #expect(!fm.fileExists(atPath: first))
        #expect(fm.fileExists(atPath: second))
    }

    @Test func unreadableFileUsesImageFromDrag() throws {
        let board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: root)
        }
        let item = NSPasteboardItem()
        item.setString(thumbnail.absoluteString, forType: .fileURL)
        let png = Data([137, 80, 78, 71, 13, 10, 26, 10])
        item.setData(png, forType: .png)
        board.writeObjects([item])
        let copy = try #require(try drop.text(from: board))
        #expect(try Data(contentsOf: URL(filePath: copy)) == png)
    }

    @Test func ordinaryDropsKeepOriginalPathsAndEscaping() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let files = ["/Desktop/Screenshot 1.png", "/Downloads/notes(2).txt"]
        board.writeObjects(files.map { NSURL(fileURLWithPath: $0) })
        #expect(try drop.text(from: board) == #"/Desktop/Screenshot\ 1.png /Downloads/notes\(2\).txt"#)
        board.clearContents()
        board.setString("https://example.org/?a=1&b=2", forType: .URL)
        #expect(try drop.text(from: board) == #"https://example.org/\?a=1\&b=2"#)
        board.clearContents()
        board.setString("echo 'hello world'", forType: .string)
        #expect(try drop.text(from: board) == "echo 'hello world'")
        #expect(!FileManager.default.fileExists(atPath: drop.directory.path))
    }
}
