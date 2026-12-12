#if ENSO_DEVTOOLS
import AppKit
import Foundation
import GhosttyKit

/// Experiment: tabs whose shell lives in herdr-core (`hc`) instead of in
/// Enso. A box tab's surface runs a small script that attaches to an `hc`
/// terminal named after the tab, creating it on first use. Quitting Enso
/// only detaches; relaunching attaches to the same running program.
///
/// Which tabs are box tabs is kept in UserDefaults, apart from state.json,
/// so the experiment needs no change to the saved tab model.
@MainActor
enum BoxTabs {
    private static let key = "devBoxTabIDs"
    static let nameKey = "ENSO_BOX_NAME"
    static let cwdKey = "ENSO_BOX_CWD"
    static let homeKey = "ENSO_BOX_HOME"
    static let resourcesKey = "ENSO_BOX_RESOURCES"

    private static var ids: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: key) }
    }

    static func isBox(_ id: UUID) -> Bool { ids.contains(id.uuidString) }

    static func mark(_ id: UUID) { ids.insert(id.uuidString) }

    /// The `hc` terminal name for a tab: 1-32 of a-z 0-9 - _.
    static func terminalName(for id: UUID) -> String {
        "enso-" + id.uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12)
    }

    /// The account's real home, even when a test run points HOME elsewhere:
    /// the core and its state belong to the account, not to this app's home.
    static var realHome: String {
        guard let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir else { return NSHomeDirectory() }
        return String(cString: dir)
    }

    static var hcPath: String { realHome + "/.local/bin/hc" }

    /// The surface command for a box tab: the path of the attach script. Its
    /// arguments travel as environment variables so no quoting is involved.
    /// Written to the temp folder, whose path has no spaces.
    static func attachCommand() -> String? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("enso-box-attach.sh")
        let script = """
        #!/bin/sh
        # Enso box tab: attach this surface to the tab's herdr-core terminal,
        # creating it on first use. The shell there gets Enso's own shell
        # integration and agent shims, so titles, folders and agent sessions
        # are reported the way they are for a plain tab.
        HOME="$\(homeKey)"; export HOME
        HC="$HOME/.local/bin/hc"
        NAME="$\(nameKey)"
        fallback() { echo "box tab: $1; opening a plain shell"; exec "${SHELL:-/bin/zsh}" -l; }
        live() { "$HC" get "$NAME" --json 2>/dev/null | grep -q '"state":"live"'; }
        [ -x "$HC" ] || fallback "hc is not installed"
        if ! live; then
          "$HC" run --bg --no-parent --name "$NAME" --cwd "$\(cwdKey)" -- /usr/bin/env \\
            ENSO_TAB_ID="$ENSO_TAB_ID" ENSO_SHIM_DIR="$ENSO_SHIM_DIR" ENSO_SESSIONS_DIR="$ENSO_SESSIONS_DIR" \\
            GHOSTTY_RESOURCES_DIR="$\(resourcesKey)" GHOSTTY_SHELL_FEATURES="cursor,title" \\
            ZDOTDIR="$\(resourcesKey)/shell-integration/zsh" \\
            "${SHELL:-/bin/zsh}" -l >/dev/null 2>&1 || live || fallback "hc could not start a terminal"
        fi
        # The detach chord (ctrl+\\) ends the attach but not the program, and a
        # tab has nothing to detach to: attach again for as long as it lives.
        while live; do
          "$HC" attach --history 5000 "$NAME" 2>/dev/null || sleep 1
        done

        """
        do {
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url.path
        } catch {
            NSLog("BoxTabs: cannot write attach script: \(error)")
            return nil
        }
    }

    /// `-EnsoBoxAll YES`: every tab this run makes a surface for is a box tab.
    static var allTabs: Bool { UserDefaults.standard.bool(forKey: "EnsoBoxAll") }

    /// What a box tab's surface needs on top of the usual spawn environment.
    static func environment(for session: TerminalSession) -> [String: String] {
        [
            nameKey: terminalName(for: session.id),
            cwdKey: (session.workingDirectory as NSString).expandingTildeInPath,
            homeKey: realHome,
            resourcesKey: ProcessInfo.processInfo.environment["GHOSTTY_RESOURCES_DIR"] ?? "",
        ]
    }

    /// `hc` with the account's real home, whatever this app's HOME says.
    nonisolated static func hc(_ arguments: [String], home: String, path: String) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    /// Whether the tab's terminal is running in the core right now. Asked
    /// once per surface: a live terminal is only attached to, while a missing
    /// one (first use, a reboot, a slept tab) starts fresh and may be typed
    /// a restore command.
    static func isLive(_ id: UUID) -> Bool {
        let process = hc(["get", terminalName(for: id), "--json"], home: realHome, path: hcPath)
        let pipe = Pipe()
        process.standardOutput = pipe
        guard (try? process.run()) != nil else { return false }
        // Read to the end and stop there: waitUntilExit would spin the run
        // loop, and a render in that window would make a second surface.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self).contains("\"state\":\"live\"")
    }

    private static func kill(_ id: UUID) {
        let process = hc(["kill", terminalName(for: id)], home: realHome, path: hcPath)
        process.standardOutput = FileHandle.nullDevice
        DispatchQueue.global(qos: .utility).async { try? process.run() }
    }

    /// A closed box tab ends its program in the core; a quit never calls this.
    static func closed(_ id: UUID) {
        guard isBox(id) else { return }
        ids.remove(id.uuidString)
        kill(id)
    }

    /// Sleep exists to free the program's memory, so a slept box tab ends its
    /// terminal too; waking starts a new one and types the saved restore.
    static func slept(_ id: UUID) {
        guard isBox(id) else { return }
        kill(id)
    }

    // MARK: Driving the experiment without a pointer

    private static var launchChecked = false
    private static var shotSource: DispatchSourceSignal?
    private static var commandSource: DispatchSourceSignal?

    /// `-EnsoBoxAuto YES` opens one box tab at launch when none is saved.
    /// `-EnsoBoxShot <path>` writes a PNG of the main window there on every
    /// SIGUSR1, so a script can look at the window without screen access.
    static func runLaunchArguments(store: TerminalSessionStore) {
        guard !launchChecked else { return }
        launchChecked = true
        BoxEvents.shared.start(store: store)
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "EnsoBoxAuto"), !store.sessions.contains(where: { isBox($0.id) }) {
            store.createSession(workingDirectory: realHome)
            if let id = store.selection { mark(id) }
        }
        if let path = defaults.string(forKey: "EnsoBoxShot"), !path.isEmpty {
            signal(SIGUSR1, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    // A window nobody can see (display asleep, screen locked)
                    // is not drawn. Ask the selected surface to draw anyway,
                    // give it a moment, then capture and dump its text.
                    // The store's live view of every tab, which state.json does not fully hold.
                    let lines = store.sessions.map { session in
                        "\(session.id.uuidString.prefix(8)) box=\(isBox(session.id)) title=\(session.title) "
                            + "process=\(session.runningProcess?.rawValue ?? "none") cwd=\(session.workingDirectory) "
                            + "sleeping=\(session.isSleeping) selected=\(session.id == store.selection)"
                    }
                    try? lines.joined(separator: "\n").write(toFile: path + ".state.txt", atomically: true, encoding: .utf8)
                    let surface = store.selection
                        .flatMap { GhosttySurfaceManager.shared.existingView(for: $0) }?.surface
                    if let surface {
                        ghostty_surface_set_occlusion(surface, true)
                        ghostty_surface_refresh(surface)
                        ghostty_surface_draw(surface)
                        writeText(of: surface, tag: GHOSTTY_POINT_VIEWPORT, to: path + ".txt")
                        writeText(of: surface, tag: GHOSTTY_POINT_SCREEN, to: path + ".scrollback.txt")
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        if let surface { ghostty_surface_draw(surface) }
                        writeShot(to: path)
                    }
                }
            }
            source.resume()
            shotSource = source

            // SIGUSR2 runs the command written in `<path>.cmd` on the selected
            // tab: sleep, wake, close, new, split, quit, select <id prefix>.
            signal(SIGUSR2, SIG_IGN)
            let commands = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
            commands.setEventHandler {
                MainActor.assumeIsolated {
                    guard let text = try? String(contentsOfFile: path + ".cmd", encoding: .utf8) else { return }
                    let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
                    guard let verb = words.first else { return }
                    let selected = store.selection
                    switch verb {
                    case "sleep": if let selected { store.putToSleep(sessionID: selected) }
                    case "wake": if let selected { store.wake(sessionID: selected) }
                    case "close": if let selected { store.close(sessionID: selected) }
                    case "new": store.createSessionInheritingWorkingDirectory()
                    case "split": store.splitSelection(direction: .horizontal)
                    case "quit":
                        // What a confirmed ⌘Q does, without the dialog.
                        QuitGuard.shared.writeQuitSnapshot()
                        exit(0)
                    case "select":
                        let prefix = words.dropFirst().first?.uppercased() ?? ""
                        if let match = store.sessions.first(where: { $0.id.uuidString.hasPrefix(prefix) }) {
                            store.setSelection(match.id, waking: false)
                        }
                    default: NSLog("BoxTabs: unknown command \(verb)")
                    }
                }
            }
            commands.resume()
            commandSource = commands
        }
    }

    /// What the surface itself holds (its screen, or everything with scrollback), read back from libghostty.
    private static func writeText(of surface: ghostty_surface_t, tag: ghostty_point_tag_e, to path: String) {
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(tag: tag, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: ghostty_point_s(tag: tag, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
            rectangle: false
        )
        var text = ghostty_text_s()
        guard ghostty_surface_read_text(surface, selection, &text) else { return }
        defer { ghostty_surface_free_text(surface, &text) }
        guard let pointer = text.text else { return }
        let data = Data(bytes: pointer, count: Int(text.text_len))
        try? data.write(to: URL(fileURLWithPath: path))
    }

    private static func writeShot(to path: String) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.width > 400 }) else {
            NSLog("BoxTabs: no window to capture")
            return
        }
        var image = windowServerImage(of: window)
        var how = "window server"
        if image == nil, let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            image = rep.cgImage
            how = "view cache"
        }
        guard let image, let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            NSLog("BoxTabs: capture failed")
            return
        }
        try? data.write(to: URL(fileURLWithPath: path))
        NSLog("BoxTabs: wrote \(path) via \(how)")
    }

    /// An app may read its own windows from the window server without the
    /// Screen Recording permission. The function is gone from the SDK, so it
    /// is looked up at run time and skipped when the system no longer has it.
    private static func windowServerImage(of window: NSWindow) -> CGImage? {
        typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "CGWindowListCreateImage") else { return nil }
        let capture = unsafeBitCast(symbol, to: Capture.self)
        // This window only (1 << 3), ignoring its shadow (1 << 0), at full resolution (1 << 3).
        return capture(.null, 1 << 3, UInt32(window.windowNumber), (1 << 0) | (1 << 3))?.takeRetainedValue()
    }
}

/// Bytes of the event stream not yet split into lines. Touched only by the
/// pipe's read handler, which runs on one serial queue.
private final class LineBuffer: @unchecked Sendable {
    nonisolated(unsafe) var data = Data()
}

/// The core's event stream, turned into what Enso tracks per tab. Box
/// programs are not Enso's children, so the process table cannot say what a
/// box tab runs or where; the core can. One `hc events` child feeds every
/// box tab's folder and foreground program into the store.
@MainActor
final class BoxEvents {
    static let shared = BoxEvents()

    struct Foreground: Equatable {
        var argv: [String]
        var cwd: String
        var pid: Int
        var name: String
    }

    private weak var store: TerminalSessionStore?
    private var process: Process?
    /// Core address (`t4`) → terminal name (`enso-…`), from records.
    private var names: [String: String] = [:]
    /// Terminal name → the pid of its own shell: that pid in the foreground means idle.
    private var shells: [String: Int] = [:]
    private var foregrounds: [String: Foreground] = [:]

    func start(store: TerminalSessionStore) {
        self.store = store
        guard process == nil, FileManager.default.isExecutableFile(atPath: BoxTabs.hcPath) else { return }
        let process = BoxTabs.hc(["events", "--json"], home: BoxTabs.realHome, path: BoxTabs.hcPath)
        let pipe = Pipe()
        process.standardOutput = pipe
        let buffer = LineBuffer()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            buffer.data.append(handle.availableData)
            while let newline = buffer.data.firstIndex(of: 0x0A) {
                let line = buffer.data.subdata(in: buffer.data.startIndex..<newline)
                buffer.data.removeSubrange(buffer.data.startIndex...newline)
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                // JSON values are plain property-list types: safe to hand to the main actor.
                nonisolated(unsafe) let message = object
                DispatchQueue.main.async { BoxEvents.shared.handle(message) }
            }
        }
        // The stream ends when the core restarts or stops; its numbering
        // starts over, so start over too, after a pause.
        process.terminationHandler = { _ in
            pipe.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                let events = BoxEvents.shared
                events.process = nil
                if let store = events.store { events.start(store: store) }
            }
        }
        guard (try? process.run()) != nil else { return }
        self.process = process
    }

    /// What the tab's terminal has in the foreground, as the resolver would
    /// say it; unresolved until the core has reported on it.
    func resolution(for id: UUID) -> ForegroundResolution {
        let name = BoxTabs.terminalName(for: id)
        guard let foreground = foregrounds[name] else { return .unresolved }
        if foreground.pid == shells[name] { return .idle }
        return .running(Self.candidates(foreground))
    }

    /// Command names, best first: the program, what an interpreter was asked
    /// to run, then the kernel's name for the process.
    static func candidates(_ foreground: Foreground) -> [String] {
        let command = { (word: String) in (word as NSString).lastPathComponent }
        var result: [String] = []
        if let invoked = foreground.argv.first { result.append(command(invoked)) }
        if let script = foreground.argv.dropFirst().first(where: { !$0.hasPrefix("-") }) { result.append(command(script)) }
        if !foreground.name.isEmpty { result.append(foreground.name) }
        return result
    }

    private func handle(_ message: [String: Any]) {
        if let terminals = message["terminals"] as? [[String: Any]] {
            terminals.forEach(record)
            return
        }
        guard let params = message["params"] as? [String: Any] else { return }
        if let terminals = params["terminals"] as? [[String: Any]] {
            terminals.forEach(record)
            return
        }
        guard let type = params["type"] as? String, let address = params["terminal"] as? String else { return }
        switch type {
        case "created", "restarted":
            if let data = params["data"] as? [String: Any] { record(data) }
        case "foreground":
            guard let name = names[address] else { return }
            apply(params["data"] as? [String: Any], to: name)
        case "finished", "removed":
            if let name = names[address] { foregrounds[name] = nil }
        default:
            break
        }
    }

    private func record(_ terminal: [String: Any]) {
        guard let address = terminal["address"] as? String, let name = terminal["name"] as? String,
              name.hasPrefix("enso-"), terminal["state"] as? String == "live" else { return }
        names[address] = name
        if let pid = terminal["pid"] as? Int { shells[name] = pid }
        apply(terminal["foreground"] as? [String: Any], to: name)
    }

    private func apply(_ data: [String: Any]?, to name: String) {
        guard let data, let pid = data["pid"] as? Int else { return }
        let foreground = Foreground(
            argv: data["argv"] as? [String] ?? [],
            cwd: data["cwd"] as? String ?? "",
            pid: pid,
            name: data["name"] as? String ?? ""
        )
        guard foregrounds[name] != foreground else { return }
        foregrounds[name] = foreground
        guard let store, let session = store.sessions.first(where: {
            BoxTabs.isBox($0.id) && BoxTabs.terminalName(for: $0.id) == name
        }) else { return }
        store.applyBoxForeground(session.id, workingDirectory: foreground.cwd, resolution: resolution(for: session.id))
    }
}
#endif
