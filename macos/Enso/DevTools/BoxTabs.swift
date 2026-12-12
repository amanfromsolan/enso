#if ENSO_DEVTOOLS
import AppKit
import Foundation
import GhosttyKit

/// Experiment: every tab's shell lives in Enso Server (`enso`, our fork of
/// herdr-core) instead of in Enso. A tab's surface runs a small script that
/// attaches to a server terminal named after the tab, creating it on first use. Quitting Enso
/// only detaches; relaunching attaches to the same running program.
///
/// There is no plain-shell path: when the server is missing or cannot start a
/// terminal, the tab shows the error and closes.
@MainActor
enum BoxTabs {
    static let nameKey = "ENSO_BOX_NAME"
    static let cwdKey = "ENSO_BOX_CWD"
    static let homeKey = "ENSO_BOX_HOME"
    static let resourcesKey = "ENSO_BOX_RESOURCES"
    static let lostKey = "ENSO_BOX_LOST"

    /// Read by the quit guard: with every program in the core, a quit only
    /// detaches, so it never asks.
    static let quitEndsNothing = true

    /// The server terminal name for a tab: 1-32 of a-z 0-9 - _.
    static func terminalName(for id: UUID) -> String {
        "enso-" + id.uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12)
    }

    /// The account's real home, even when a test run points HOME elsewhere:
    /// the core and its state belong to the account, not to this app's home.
    static var realHome: String {
        guard let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir else { return NSHomeDirectory() }
        return String(cString: dir)
    }

    static let serverKey = "ENSO_BOX_SERVER"

    /// The `enso` command. `-EnsoServerPath <path>` names one outright;
    /// otherwise an installed one, then the fork's own debug build, which is
    /// all there is until the server ships inside the app.
    static var serverPath: String {
        if let named = UserDefaults.standard.string(forKey: "EnsoServerPath"), !named.isEmpty { return named }
        let candidates = [
            realHome + "/.local/bin/enso",
            realHome + "/Library/Caches/enso-server/target/debug/enso",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? candidates[0]
    }

    /// The surface command for a tab: the path of the attach script. Its
    /// arguments travel as environment variables so no quoting is involved.
    /// Written to the temp folder, whose path has no spaces. If it cannot be
    /// written the path is returned all the same: the surface then fails to
    /// start, which is the wanted outcome when there is no way into the core.
    static func attachCommand() -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("enso-box-attach.sh")
        let script = """
        #!/bin/sh
        # Enso tab: attach this surface to the tab's Enso Server terminal,
        # creating it on first use. The shell there gets Enso's own shell
        # integration and agent shims, so titles, folders and agent sessions
        # are reported through the attach.
        HOME="$\(homeKey)"; export HOME
        # `enso` starts the core when none is running, and the core keeps the
        # folder it was started from. One inside Documents or Desktop leaves
        # it waiting on a macOS permission before it can answer anyone.
        cd /
        HC="$\(serverKey)"
        NAME="$\(nameKey)"
        # No plain shell to fall back to: say what went wrong, wait to be
        # read, then end, which closes the tab.
        fail() {
          printf '\\nEnso could not open this tab in the core.\\n%s\\n\\nPress return to close.\\n' "$1"
          read _
          exit 1
        }
        # A core that is stuck answers nobody: never wait on it without end.
        limit() {
          s=$1; shift
          "$@" & p=$!
          ( sleep "$s"; kill "$p" ) >/dev/null 2>&1 & w=$!
          wait "$p"; r=$?
          kill "$w" 2>/dev/null
          return $r
        }
        state() { limit 5 "$HC" get "$NAME" --json 2>/dev/null; }
        live() { state | grep -q '"state":"live"'; }
        # 0: running. 1: ended (the shell exited, or the tab was closed or
        # slept). 2: the core no longer has it (the core's holder died).
        # 3: no answer; a restarting core gives none for a few seconds.
        check() {
          n=0
          while [ $n -lt 8 ]; do
            case "$(state)" in
              *'"state":"live"'*) return 0 ;;
              *'"reason":"holder_lost"'*|*'"kind":"not_found"'*) return 2 ;;
              *'"state":'*) return 1 ;;
            esac
            n=$((n + 1)); sleep 1
          done
          return 3
        }
        # What runs in the core: the user's shell with Enso's shell
        # integration and agent shims, so titles, folders and agent sessions
        # are reported through the attach as they are for a plain shell.
        R="$\(resourcesKey)"
        SH="${ENSO_BOX_SHELL:-${SHELL:-/bin/zsh}}"
        set -- ENSO_TAB_ID="$ENSO_TAB_ID" ENSO_SHIM_DIR="$ENSO_SHIM_DIR" ENSO_SESSIONS_DIR="$ENSO_SESSIONS_DIR" \\
          GHOSTTY_RESOURCES_DIR="$R" GHOSTTY_SHELL_FEATURES="cursor,title"
        # The core names a generic terminal type. The screen is Ghostty at
        # both ends, so name Ghostty's own, as a plain tab does.
        TI="${TERMINFO:-${R%/*}/terminfo}"
        [ -e "$TI/78/xterm-ghostty" ] && set -- "$@" TERM=xterm-ghostty TERMINFO="$TI"
        # The shims lead the search path from the start, as in a plain tab.
        # zsh and bash put them back after the user's own files run; a shell
        # with no such hook (fish, the system's bash) keeps this order.
        [ -d "$ENSO_SHIM_DIR" ] && set -- "$@" PATH="$ENSO_SHIM_DIR:$PATH"
        # Each shell is handed the integration the way Ghostty hands it over.
        case "${SH##*/}" in
          zsh)
            [ -n "${ZDOTDIR:-}" ] && set -- "$@" GHOSTTY_ZSH_ZDOTDIR="$ZDOTDIR"
            set -- "$@" ZDOTDIR="$R/shell-integration/zsh" "$SH" -l ;;
          bash)
            # The script needs bash 4; the system's 3.2 runs without it.
            if "$SH" -c '[ "${BASH_VERSINFO[0]}" -ge 4 ]' 2>/dev/null; then
              set -- "$@" ENV="$R/shell-integration/bash/ghostty.bash" GHOSTTY_BASH_INJECT=1 \\
                HISTFILE="$HOME/.bash_history" "$SH" --posix -l
            else
              set -- "$@" "$SH" -l
            fi ;;
          fish)
            set -- "$@" XDG_DATA_DIRS="$R/shell-integration:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}" \\
              GHOSTTY_SHELL_INTEGRATION_XDG_DIR="$R/shell-integration" "$SH" -l ;;
          *) set -- "$@" "$SH" -l ;;
        esac
        [ -x "$HC" ] || fail "Enso Server is not installed at $HC"
        rm -f "$\(lostKey)"
        if ! live; then
          ERR=$(limit 30 "$HC" run --bg --no-parent --name "$NAME" --cwd "$\(cwdKey)" -- /usr/bin/env "$@" 2>&1 >/dev/null) \\
            || live || fail "Enso Server could not start a terminal: $ERR"
        fi
        # The detach chord (ctrl+\\) ends the attach but not the program, and a
        # tab has nothing to detach to: attach again for as long as it lives.
        while :; do
          check
          case $? in
            0) "$HC" attach --history 5000 "$NAME" 2>/dev/null || sleep 1 ;;
            1) exit 0 ;;
            # Lost with the core's holder. Leave a note and end: Enso then
            # rebuilds the tab as it does on wake, agent included.
            2) : > "$\(lostKey)"; exit 0 ;;
            *) fail "The core is not answering." ;;
          esac
        done

        """
        do {
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        } catch {
            NSLog("BoxTabs: cannot write attach script: \(error)")
        }
        return url.path
    }

    /// What a tab's surface needs on top of the usual spawn environment.
    static func environment(for session: TerminalSession) -> [String: String] {
        var environment = base(for: session)
        // `-EnsoBoxShell <path>`: try another shell without changing the account's.
        if let shell = UserDefaults.standard.string(forKey: "EnsoBoxShell"), !shell.isEmpty {
            environment["ENSO_BOX_SHELL"] = shell
        }
        return environment
    }

    private static func base(for session: TerminalSession) -> [String: String] {
        [
            nameKey: terminalName(for: session.id),
            cwdKey: (session.workingDirectory as NSString).expandingTildeInPath,
            homeKey: realHome,
            resourcesKey: ProcessInfo.processInfo.environment["GHOSTTY_RESOURCES_DIR"] ?? "",
            lostKey: lostMarker(for: session.id),
            serverKey: serverPath,
        ]
    }

    /// `enso` with the account's real home, whatever this app's HOME says.
    nonisolated static func server(_ arguments: [String], home: String, path: String) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home
        process.environment = environment
        // See the attach script: a core started from here must not sit in a protected folder.
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    /// Whether the tab's terminal is running in the core right now. Asked
    /// once per surface: a live terminal is only attached to, while a missing
    /// one (first use, a reboot, a slept tab) starts fresh and may be typed
    /// a restore command.
    static func isLive(_ id: UUID) -> Bool {
        let process = server(["get", terminalName(for: id), "--json"], home: realHome, path: serverPath)
        let pipe = Pipe()
        process.standardOutput = pipe
        guard (try? process.run()) != nil else { return false }
        // Wait here rather than with waitUntilExit, which would spin the run
        // loop: a render in that window would make a second surface. But a
        // stuck core answers nobody, and this is the main thread: give up
        // after a few seconds and call it live, so nothing is typed into a
        // program that may well be running.
        let answer = LineBuffer()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            answer.data = pipe.fileHandleForReading.readDataToEndOfFile()
            done.signal()
        }
        guard done.wait(timeout: .now() + 4) == .success else {
            process.terminate()
            return true
        }
        return String(decoding: answer.data, as: UTF8.self).contains("\"state\":\"live\"")
    }

    private static func kill(_ id: UUID) {
        let process = server(["kill", terminalName(for: id)], home: realHome, path: serverPath)
        process.standardOutput = FileHandle.nullDevice
        DispatchQueue.global(qos: .utility).async { try? process.run() }
    }

    /// Where the attach script notes that the core lost the tab's terminal.
    private static func lostMarker(for id: UUID) -> String {
        FileManager.default.temporaryDirectory.appendingPathComponent("enso-box-lost-" + terminalName(for: id)).path
    }

    /// Whether the tab's attach ended because its terminal was lost, not
    /// because its shell exited. Reading the note removes it.
    static func takeLost(_ id: UUID) -> Bool {
        let path = lostMarker(for: id)
        guard FileManager.default.fileExists(atPath: path) else { return false }
        try? FileManager.default.removeItem(atPath: path)
        return true
    }

    /// Ctrl+\ is the attach's own detach chord and never reaches the
    /// program through it: hand the key to the program through the core.
    static func sendDetachChord(to id: UUID) {
        let process = server(["keys", terminalName(for: id), "ctrl+\\"], home: realHome, path: serverPath)
        process.standardOutput = FileHandle.nullDevice
        DispatchQueue.global(qos: .userInteractive).async { try? process.run() }
    }

    /// A closed tab ends its program in the core; a quit never calls this.
    static func closed(_ id: UUID) { kill(id) }

    /// Sleep exists to free the program's memory, so a slept tab ends its
    /// terminal too; waking starts a new one and types the saved restore.
    static func slept(_ id: UUID) { kill(id) }

    // MARK: Driving the experiment without a pointer

    private static var launchChecked = false
    private static var shotSource: DispatchSourceSignal?
    private static var commandSource: DispatchSourceSignal?

    /// Starts the event stream. `-EnsoBoxShot <path>` writes a PNG of the main window there on every
    /// SIGUSR1, so a script can look at the window without screen access.
    static func runLaunchArguments(store: TerminalSessionStore) {
        guard !launchChecked else { return }
        launchChecked = true
        BoxEvents.shared.start(store: store)
        let defaults = UserDefaults.standard
        // Left by the opt-in version of the experiment.
        defaults.removeObject(forKey: "devBoxTabIDs")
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
                        "\(session.id.uuidString.prefix(8)) title=\(session.title) "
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
            // tab: sleep, wake, close, new, split, quit, cmdq, type <text>,
            // key <keycode> [ctrl], resize <w> <h>, select <id prefix>.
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
                    case "cmdq":
                        // The real ⌘Q path, quit guard included.
                        NSApp.terminate(nil)
                    case "type":
                        // Text through the surface, as typing delivers it.
                        let typed = text.drop(while: \.isWhitespace).dropFirst(verb.count).dropFirst()
                            .trimmingCharacters(in: .newlines)
                        if let surface = selected.flatMap({ GhosttySurfaceManager.shared.existingView(for: $0) })?.surface {
                            typed.withCString { ghostty_surface_text(surface, $0, UInt(typed.utf8.count)) }
                        }
                    case "key":
                        // key <mac keycode> [ctrl]: one press and release.
                        guard let code = words.dropFirst().first.flatMap({ UInt32($0) }),
                              let surface = selected.flatMap({ GhosttySurfaceManager.shared.existingView(for: $0) })?.surface
                        else { return }
                        var key = ghostty_input_key_s()
                        key.keycode = code
                        if words.contains("ctrl") { key.mods = GHOSTTY_MODS_CTRL }
                        key.action = GHOSTTY_ACTION_PRESS
                        if code == 36 {
                            "\r".withCString { key.text = $0; _ = ghostty_surface_key(surface, key) }
                            key.text = nil
                        } else {
                            _ = ghostty_surface_key(surface, key)
                        }
                        key.action = GHOSTTY_ACTION_RELEASE
                        _ = ghostty_surface_key(surface, key)
                    case "ctrlbackslash":
                        // A real key event, through the view's own keyDown.
                        if let view = selected.flatMap({ GhosttySurfaceManager.shared.existingView(for: $0) }),
                           let event = NSEvent.keyEvent(
                               with: .keyDown, location: .zero, modifierFlags: .control, timestamp: 0,
                               windowNumber: view.window?.windowNumber ?? 0, context: nil,
                               characters: "\u{1C}", charactersIgnoringModifiers: "\\", isARepeat: false, keyCode: 42
                           ) {
                            view.keyDown(with: event)
                        }
                    case "click":
                        // click <x> <y>: a left click at a point in the surface, from its top left.
                        let point = words.dropFirst().compactMap { Double($0) }
                        if point.count == 2,
                           let surface = selected.flatMap({ GhosttySurfaceManager.shared.existingView(for: $0) })?.surface {
                            ghostty_surface_mouse_pos(surface, point[0], point[1], GHOSTTY_MODS_NONE)
                            _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, GHOSTTY_MODS_NONE)
                            _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, GHOSTTY_MODS_NONE)
                        }
                    case "resize":
                        let size = words.dropFirst().compactMap { Double($0) }
                        if size.count == 2, let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.width > 400 }) {
                            var frame = window.frame
                            frame.size = NSSize(width: size[0], height: size[1])
                            window.setFrame(frame, display: true)
                        }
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

/// Bytes handed from a pipe's reader to whoever waits for them: the event
/// stream's unsplit lines, or one command's whole answer.
private final class LineBuffer: @unchecked Sendable {
    nonisolated(unsafe) var data = Data()
}

/// The core's event stream, turned into what Enso tracks per tab. A tab's
/// program is not Enso's child, so the process table cannot say what it
/// runs or where; the core can. One `enso events` child feeds every
/// tab's folder and foreground program into the store.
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
        guard process == nil else { return }
        guard FileManager.default.isExecutableFile(atPath: BoxTabs.serverPath) else {
            // Not installed yet: look again later, so installing it is enough.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { BoxEvents.shared.start(store: store) }
            return
        }
        let process = BoxTabs.server(["events", "--json"], home: BoxTabs.realHome, path: BoxTabs.serverPath)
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
        guard let store, let session = store.sessions.first(where: { BoxTabs.terminalName(for: $0.id) == name })
        else { return }
        store.applyBoxForeground(session.id, workingDirectory: foreground.cwd, resolution: resolution(for: session.id))
    }
}
#endif
