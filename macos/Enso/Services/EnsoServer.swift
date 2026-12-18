import AppKit
import Foundation

/// Every tab's shell lives in Enso Server (`enso`, our fork of herdr-core)
/// instead of in Enso. A tab's surface runs a small script that attaches to a
/// server terminal named after the tab, creating it on first use. Terminals
/// started with `enso run` attach by their existing address instead. Quitting
/// Enso only detaches; relaunching attaches to the same running program.
///
/// A failed connection leaves the tab open for a retry.
@MainActor
enum EnsoServer {
    static let nameKey = "ENSO_ATTACH_NAME"
    static let cwdKey = "ENSO_ATTACH_CWD"
    static let homeKey = "ENSO_ATTACH_HOME"
    static let resourcesKey = "ENSO_ATTACH_RESOURCES"
    static let exitKey = "ENSO_ATTACH_EXIT"
    static let restoreKey = "ENSO_ATTACH_RESTORE"
    static let externalKey = "ENSO_ATTACH_EXTERNAL"

    /// Read by the quit guard: with every program in the core, a quit only
    /// detaches, so it never asks.
    nonisolated static let quitEndsNothing = true

    /// The server terminal name for a tab: 1-32 of a-z 0-9 - _.
    static func terminalName(for id: UUID) -> String {
        "enso-" + id.uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12)
    }

    /// The account's real home, even when a test run points HOME elsewhere:
    /// the core and its state belong to the account, not to this app's home.
    /// `-EnsoServerHome <dir>` gives a test its own install and state.
    nonisolated static let realHome: String = {
        if let named = UserDefaults.standard.string(forKey: "EnsoServerHome"), !named.isEmpty { return named }
        guard let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir else { return NSHomeDirectory() }
        return String(cString: dir)
    }()

    /// One core per channel, so a test build never touches the release's
    /// tabs. `-EnsoServerSession <name>` names another.
    nonisolated static let session: String = {
        if let named = UserDefaults.standard.string(forKey: "EnsoServerSession"), !named.isEmpty { return named }
        // The unit tests run inside the app: keep them off anyone's tabs.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return "enso-test" }
        switch Bundle.main.bundleIdentifier {
        case "com.amanchaudhary.enso": return "enso"
        case "com.amanchaudhary.enso.next": return "enso-next"
        default: return "enso-dev"
        }
    }()

    static let serverKey = "ENSO_ATTACH_SERVER"

    /// The server command every tab uses, settled once per launch.
    static let serverPath: String = locate()

    /// Enso carries the server inside its bundle but never runs it from
    /// there: an app update would pull the executable out from under running
    /// terminals. The server installs itself under ~/.local/share/enso-server,
    /// where every channel shares the newest copy, and is updated the planned
    /// way, which keeps terminals running.
    ///
    /// Runs on the main thread before the first tab attaches. It costs a few
    /// short commands on a normal launch and about a second after an update.
    private static func locate() -> String {
        let defaults = UserDefaults.standard
        let files = FileManager.default
        if let named = defaults.string(forKey: "EnsoServerPath"), !named.isEmpty { return named }
        let installed = realHome + "/.local/bin/enso-server"
        // `-EnsoServerBundle <path>` stands in for the copy inside the app (tests).
        let bundled = defaults.string(forKey: "EnsoServerBundle").flatMap { $0.isEmpty ? nil : $0 }
            ?? Bundle.main.bundleURL
                .appendingPathComponent("Contents/Helpers/Enso Server.app/Contents/MacOS/enso-server").path
        guard files.isExecutableFile(atPath: bundled), let shipped = version(of: bundled) else {
            // A build with no server inside (run straight from Xcode): an
            // installed one, then the fork's own build.
            let candidates = [installed, realHome + "/Library/Caches/enso-server/target/debug/enso-server"]
            return candidates.first { files.isExecutableFile(atPath: $0) } ?? candidates[0]
        }
        if let have = version(of: installed) {
            // Never backwards: another channel may have installed a newer one.
            if older(have, than: shipped) {
                let said = run(installed, ["update", "--from", bundled], timeout: 90)
                NSLog("Enso Server: update \(have) -> \(shipped): \(said ?? "no answer")")
            }
        } else {
            // The installer links the command into ~/.local/bin, which most
            // accounts do not have yet, and does not make it.
            try? files.createDirectory(atPath: realHome + "/.local/bin", withIntermediateDirectories: true)
            let said = run(bundled, ["--enso-install-bundle", bundled, installed], timeout: 90)
            NSLog("Enso Server: install \(shipped): \(said ?? "no answer")")
        }
        guard let now = version(of: installed) else {
            // The install did not take (a read-only home, a damaged copy).
            // Tabs still work from the copy inside the app.
            NSLog("Enso Server: no working install at \(installed); running the bundled copy")
            return bundled
        }
        // A core left running by an older install, updated by another
        // channel: restart it onto the installed version. Terminals stay.
        if let status = run(installed, ["server", "status", "--json"], timeout: 20),
           let object = try? JSONSerialization.jsonObject(with: Data(status.utf8)) as? [String: Any],
           let running = object["version"] as? String, older("enso " + running, than: now) {
            let said = run(installed, ["server", "restart", "--json"], timeout: 60)
            NSLog("Enso Server: core \(running) restarted onto \(now): \(said ?? "no answer")")
        }
        return installed
    }

    /// What a server binary says it is (`enso 0.1.23`), if it runs at all.
    private static func version(of path: String) -> String? {
        guard FileManager.default.isExecutableFile(atPath: path),
              let said = run(path, ["--version"], timeout: 10)?.trimmingCharacters(in: .whitespacesAndNewlines),
              said.hasPrefix("enso ") else { return nil }
        return said
    }

    /// `enso 0.1.9` is older than `enso 0.2.0`; anything unreadable is not older.
    static func older(_ a: String, than b: String) -> Bool {
        func parts(_ v: String) -> [Int]? {
            guard v.hasPrefix("enso ") else { return nil }
            let numbers = v.dropFirst(5).split(whereSeparator: { $0 == "." || $0 == "-" }).prefix(3).map { Int($0) }
            return numbers.count == 3 && !numbers.contains(nil) ? numbers.compactMap { $0 } : nil
        }
        guard let a = parts(a), let b = parts(b) else { return false }
        return a.lexicographicallyPrecedes(b)
    }

    /// Runs a server command to its end and returns what it printed, or nil
    /// when it could not start, failed, or took too long. Waits without
    /// spinning the run loop. JSON errors (on stderr) can distinguish a
    /// missing terminal from an unreachable server.
    nonisolated private static func run(
        _ path: String, _ arguments: [String], timeout: TimeInterval, includeErrors: Bool = false
    ) -> String? {
        let process = server(arguments, home: realHome, path: path)
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        guard (try? process.run()) != nil else { return nil }
        let answer = LineBuffer()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            answer.data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            return nil
        }
        let said = String(decoding: answer.data, as: UTF8.self)
        guard process.terminationStatus == 0 || includeErrors else {
            NSLog("Enso Server: \(arguments.first ?? "") failed: \(said)")
            return nil
        }
        return said
    }

    /// The surface command for a tab: the path of the attach script. Its
    /// arguments travel as environment variables so no quoting is involved.
    /// Written to the temp folder, whose path has no spaces. If it cannot be
    /// written the path is returned all the same: the surface then fails to
    /// start, which is the wanted outcome when there is no way into the core.
    static func attachCommand() -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("enso-attach-\(getpid()).sh")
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
        RESTORE="$\(restoreKey)"
        unset \(restoreKey)
        trap ':' INT
        retry() {
          printf '\\n%s\\nPress Return to retry.\\n' "$1"
          IFS= read -r _ || sleep 1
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
        state() { limit 5 "$HC" get "$NAME" --json 2>&1; }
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
              *'"state":"finished"'*) return 1 ;;
            esac
            n=$((n + 1)); sleep 1
          done
          return 3
        }
        # What runs in the core: the user's shell with Enso's shell
        # integration and agent shims, so titles, folders and agent sessions
        # are reported through the attach as they are for a plain shell.
        R="$\(resourcesKey)"
        SH="${ENSO_ATTACH_SHELL:-${SHELL:-/bin/zsh}}"
        set -- ENSO_TAB_ID="$ENSO_TAB_ID" ENSO_SHIM_DIR="$ENSO_SHIM_DIR" ENSO_SESSIONS_DIR="$ENSO_SESSIONS_DIR" \\
          GHOSTTY_RESOURCES_DIR="$R" GHOSTTY_SHELL_FEATURES="${GHOSTTY_SHELL_FEATURES:-cursor,title}" \\
          SHLVL=0
        # (SHLVL: the core's environment comes from a login shell, and the
        # tab's shell must still count as the first.)
        # What Ghostty gives a plain tab's shell and the core does not know:
        # the language, the colour and program names, its own folders. This
        # script was started by Ghostty, so they are all in its environment.
        for V in LANG LANGUAGE COLORTERM TERM_PROGRAM TERM_PROGRAM_VERSION GHOSTTY_BIN_DIR XDG_DATA_DIRS MANPATH; do
          eval "X=\\${$V-}"
          [ -n "$X" ] && set -- "$@" "$V=$X"
        done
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
        # An imported terminal already exists. Its address is not a name
        # that can be recreated, even when a connection fails mid-attach.
        while [ "$\(externalKey)" != 1 ] && ! live; do
          if [ ! -x "$HC" ]; then
            retry "Enso Server is not installed at $HC"
            continue
          fi
          if ! result=$(limit 30 "$HC" run --json --bg --no-parent --name "$NAME" --cwd "$\(cwdKey)" -- /usr/bin/env "$@" 2>&1); then
            live && break
            retry "Enso Server could not open this tab: $result"
            continue
          fi
          # Only the newly created shell gets the restore. Never queue it
          # on this script's stdin, where it could answer a retry prompt or
          # reach an already-running program after a failed lookup.
          if [ -n "$RESTORE" ]; then
            address=$(printf '%s' "$result" | /usr/bin/plutil -extract address raw -o - -)
            if [ -z "$address" ] || ! limit 15 "$HC" send "$address" "$RESTORE" >/dev/null; then
              printf '\\nCould not confirm agent restore. Check the terminal before resuming manually.\\n'
            fi
          fi
          break
        done
        # The detach chord (ctrl+\\) ends the attach but not the program, and a
        # tab has nothing to detach to: attach again for as long as it lives.
        while :; do
          check
          case $? in
            0) "$HC" attach --history 5000 "$NAME" 2>/dev/null || sleep 1 ;;
            1) : > "$\(exitKey)"; exit 0 ;;
            2) if [ "$\(externalKey)" = 1 ]; then : > "$\(exitKey)"; fi; exit 0 ;;
            *) retry "Enso Server is not answering." ;;
          esac
        done

        """
        do {
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        } catch {
            NSLog("EnsoServer: cannot write attach script: \(error)")
        }
        return url.path
    }

    /// What a tab's surface needs on top of the usual spawn environment.
    static func environment(for session: TerminalSession) -> [String: String] {
        var environment = base(for: session)
        // The CLI also lives here when agent recording is off. The agent
        // wrappers pass through unless ENSO_SESSIONS_DIR is set.
        environment["ENSO_SHIM_DIR"] = AgentShimInstaller.shimBinDirectory.path
        // `-EnsoBoxShell <path>`: try another shell without changing the account's.
        if let shell = UserDefaults.standard.string(forKey: "EnsoBoxShell"), !shell.isEmpty {
            environment["ENSO_ATTACH_SHELL"] = shell
        }
        return environment
    }

    private static func base(for session: TerminalSession) -> [String: String] {
        let exit = exitMarker(for: session.id)
        try? FileManager.default.removeItem(atPath: exit)
        return [
            nameKey: session.serverTarget,
            externalKey: session.externalTerminal == nil ? "0" : "1",
            cwdKey: (session.workingDirectory as NSString).expandingTildeInPath,
            homeKey: realHome,
            resourcesKey: ProcessInfo.processInfo.environment["GHOSTTY_RESOURCES_DIR"] ?? "",
            exitKey: exit,
            serverKey: serverPath,
            "ENSO_SESSION": EnsoServer.session,
        ]
    }

    /// `enso` with the account's real home, whatever this app's HOME says.
    nonisolated static func server(_ arguments: [String], home: String, path: String) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        // Not the loader's settings: under a debugger or the test runner they
        // would inject this app's tooling into the server and its terminals.
        var environment = ProcessInfo.processInfo.environment
            .filter { !$0.key.hasPrefix("DYLD_") && !$0.key.hasPrefix("XCTest") && !$0.key.hasPrefix("XCInject") }
        environment["HOME"] = home
        environment["ENSO_SESSION"] = session
        process.environment = environment
        // See the attach script: a core started from here must not sit in a protected folder.
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    /// A failed inventory is not an empty one. Never expire tabs on a guess.
    static func liveTerminalNames() async -> Set<String>? {
        let path = serverPath
        return await Task.detached(priority: .utility) {
            guard let reply = run(path, ["ls", "--json"], timeout: 5),
                  let object = try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any],
                  let rows = object["terminals"] as? [[String: Any]] else { return nil }
            return Set(rows.flatMap { [$0["name"] as? String, $0["address"] as? String].compactMap { $0 } })
        }.value
    }

    /// Only a confirmed shell exit may remove a tab. An interrupted attach
    /// or a lost holder must leave the tab and its restore records intact.
    private static func exitMarker(for id: UUID) -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("enso-exit-\(getpid())-" + terminalName(for: id)).path
    }

    static func takeExit(_ id: UUID) -> Bool {
        let path = exitMarker(for: id)
        guard FileManager.default.fileExists(atPath: path) else { return false }
        try? FileManager.default.removeItem(atPath: path)
        return true
    }

    /// Ctrl+\ is the attach's own detach chord and never reaches the
    /// program through it: hand the key to the program through the core.
    static func sendDetachChord(to target: String) {
        let process = server(["keys", target, "ctrl+\\"], home: realHome, path: serverPath)
        process.standardOutput = FileHandle.nullDevice
        DispatchQueue.global(qos: .userInteractive).async { try? process.run() }
    }

    /// `kill` waits for the program to exit but can also time out and
    /// return a live record. A wake must wait for a definitive answer.
    @discardableResult
    static func stop(_ target: String) -> Task<Bool, Never> {
        let path = serverPath
        return Task.detached(priority: .userInitiated) {
            guard let reply = run(path, ["kill", target, "--json"], timeout: 10, includeErrors: true),
                  let record = try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any]
            else { return false }
            return record["state"] as? String == "finished"
                || (record["error"] as? [String: Any])?["kind"] as? String == "not_found"
        }
    }
}


/// Bytes handed from a pipe's reader to whoever waits for them: the event
/// stream's unsplit lines, or one command's whole answer.
nonisolated private final class LineBuffer: @unchecked Sendable {
    nonisolated(unsafe) var data = Data()
}

/// The core's event stream, turned into what Enso tracks per tab. A tab's
/// program is not Enso's child, so the process table cannot say what it
/// runs or where; the core can. One `enso events` child feeds every
/// tab's folder and foreground program into the store.
@MainActor
final class EnsoServerEvents {
    static let shared = EnsoServerEvents()

    struct Foreground: Equatable {
        var argv: [String]
        var cwd: String
        var pid: Int
        var name: String
    }

    private weak var store: TerminalSessionStore?
    private var process: Process?
    private var tabs: [String: UUID] = [:]
    private(set) var addresses: [UUID: String] = [:]
    private(set) var names: [UUID: String] = [:]
    private var shells: [UUID: Int] = [:]
    private var foregrounds: [UUID: Foreground] = [:]
    /// Tabs whose terminal reports `working`; mirrored into the store.
    private var working: Set<UUID> = []

    init(store: TerminalSessionStore? = nil) {
        self.store = store
    }

    func start(store: TerminalSessionStore) {
        self.store = store
        guard process == nil else { return }
        guard FileManager.default.isExecutableFile(atPath: EnsoServer.serverPath) else {
            // Not installed yet: look again later, so installing it is enough.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { EnsoServerEvents.shared.start(store: store) }
            return
        }
        let process = EnsoServer.server(["events", "--json"], home: EnsoServer.realHome, path: EnsoServer.serverPath)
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
                DispatchQueue.main.async { EnsoServerEvents.shared.handle(message) }
            }
        }
        // The stream ends when the core restarts or stops; its numbering
        // starts over, so start over too, after a pause.
        process.terminationHandler = { _ in
            pipe.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                let events = EnsoServerEvents.shared
                events.process = nil
                if let store = events.store { events.start(store: store) }
            }
        }
        guard (try? process.run()) != nil else { return }
        self.process = process
        if titleTimer == nil {
            titleTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { _ in
                DispatchQueue.main.async { EnsoServerEvents.shared.syncTitles() }
            }
        }
    }

    /// What `enso ls` shows as a terminal's title: the tab's, kept on it as a label.
    private static let titleLabel = "enso.title"
    private var titleTimer: Timer?
    /// Terminal address → the title last sent for it.
    private var sentTitles: [String: String] = [:]

    /// Sends each tab's title to its terminal when it changed. Titles can
    /// change many times a second (a spinner in one), so this looks every few
    /// seconds rather than following each change.
    private func syncTitles() {
        guard let store else { return }
        for session in store.spaces.flatMap(\.sessions) {
            guard let address = addresses[session.id], sentTitles[address] != session.title else { continue }
            sentTitles[address] = session.title
            let label = EnsoServer.server(
                ["label", address, "\(Self.titleLabel)=\(session.title)"],
                home: EnsoServer.realHome, path: EnsoServer.serverPath
            )
            label.standardOutput = FileHandle.nullDevice
            label.standardError = FileHandle.nullDevice
            try? label.run()
        }
    }

    /// What the tab's terminal has in the foreground, as the resolver would
    /// say it; unresolved until the core has reported on it.
    func resolution(for id: UUID) -> ForegroundResolution {
        guard let foreground = foregrounds[id] else { return .unresolved }
        if foreground.pid == shells[id] { return .idle }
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

    /// Forget before killing on sleep, even if `finished` arrives after a
    /// fast wake. The address of the new shell will be different.
    func forget(_ id: UUID) {
        guard let address = addresses.removeValue(forKey: id) else { return }
        tabs[address] = nil
        names[id] = nil
        shells[id] = nil
        foregrounds[id] = nil
        sentTitles[address] = nil
        working.remove(id)
        store?.setWorking(id, false)
    }

    func handle(_ message: [String: Any]) {
        let params = message["params"] as? [String: Any] ?? message
        if let terminals = params["terminals"] as? [[String: Any]] {
            // Initial subscription and missed-event recovery are full snapshots.
            // Clear stale addresses before the server can reuse any names.
            tabs.removeAll()
            addresses.removeAll()
            names.removeAll()
            shells.removeAll()
            foregrounds.removeAll()
            sentTitles.removeAll()
            working.removeAll()
            for terminal in terminals where terminal["state"] as? String == "live" { record(terminal) }
            store?.setWorkingSessions(working)
            // --rm jobs can exit and disappear entirely while the app is
            // closed. Only a full snapshot can establish that absence.
            if terminals.allSatisfy({ $0["address"] is String && $0["state"] is String }) {
                for tab in store?.sessions ?? [] where tab.externalTerminal != nil && addresses[tab.id] == nil {
                    store?.serverTerminalEnded(tab.id)
                }
            }
            return
        }
        guard let type = params["type"] as? String, let address = params["terminal"] as? String else { return }
        switch type {
        case "created", "restarted":
            if let data = params["data"] as? [String: Any] { record(data) }
        case "foreground":
            guard let id = tabs[address] else { return }
            apply(params["data"] as? [String: Any], to: id)
        case "status":
            guard let id = tabs[address] else { return }
            noteStatus((params["data"] as? [String: Any])?["status"], for: id)
        case "finished", "removed":
            guard let id = tabs[address], addresses[id] == address else { return }
            forget(id)
            let reason = (params["data"] as? [String: Any])?["reason"] as? String
            // A holder crash or core shutdown is recoverable for an app
            // shell. Never turn a disconnect into a user-requested close.
            if reason == "killed" || reason == "exited"
                || store?.sessions.first(where: { $0.id == id })?.externalTerminal != nil {
                store?.serverTerminalEnded(id)
            }
        case "labels":
            let labels = (params["data"] as? [String: Any])?["labels"] as? [String: Any]
            if labels?[Self.showLabel] != nil { show(address) }
        default:
            break
        }
    }

    /// What `enso show <t>` sets on a terminal to ask for its tab.
    private static let showLabel = "enso.show"

    /// Brings that terminal's tab forward, then takes the request off the
    /// terminal: the command waits for exactly that to report it happened.
    private func show(_ address: String) {
        guard let id = tabs[address], store?.reveal(id) == true else { return }
        NSApp.activate(ignoringOtherApps: true)
        let done = EnsoServer.server(
            ["label", address, "\(Self.showLabel)="], home: EnsoServer.realHome, path: EnsoServer.serverPath
        )
        done.standardOutput = FileHandle.nullDevice
        done.standardError = FileHandle.nullDevice
        try? done.run()
    }

    private func record(_ terminal: [String: Any]) {
        guard let store, let address = terminal["address"] as? String,
              address.wholeMatch(of: /t[1-9][0-9bcdfghjkmnpqrstvwxyz]*/) != nil,
              terminal["state"] as? String == "live" else { return }
        let name = terminal["name"] as? String
        let labels = terminal["labels"] as? [String: String]
        let argv = terminal["argv"] as? [String] ?? []
        let id: UUID
        // An archived tab is asleep, and must not come back as a second tab.
        if let existing = store.knownSessions.first(where: {
            $0.externalTerminal?.address == address || ($0.externalTerminal == nil && $0.serverTarget == name)
        }) {
            guard !existing.isSleeping else { return }
            id = existing.id
        } else {
            // An in-flight create for a just-closed app tab must not
            // resurrect it. Other names (including enso-build) are public.
            guard !store.isStateReadOnly, name?.wholeMatch(of: /enso-[a-f0-9]{12}/) == nil else { return }
            let parent = (terminal["parent"] as? String).flatMap { tabs[$0] }
            let space = store.spaces.first { $0.sessions.contains { $0.id == parent } } ?? store.activeSpace
            let title = labels?[Self.titleLabel] ?? name ?? argv.first.map { ($0 as NSString).lastPathComponent } ?? address
            var tab = TerminalSession(title: title, titleOrigin: name == nil ? .shell : .user,
                                      workingDirectory: terminal["cwd"] as? String ?? NSHomeDirectory(),
                                      accent: .cycling(index: store.sessions.count))
            tab.externalTerminal = .init(session: EnsoServer.session, address: address)
            store.addServerTab(tab, in: space.id)
            id = tab.id
        }
        if addresses[id] != address { forget(id) }
        tabs[address] = id
        addresses[id] = address
        names[id] = name
        // A CLI job can itself be the root process (e.g. `enso run claude`).
        let root = argv.first.map { ($0 as NSString).lastPathComponent } ?? ""
        let shell = ["zsh", "bash", "fish", "sh", "dash", "ksh", "tcsh", "nu"].contains(root)
        shells[id] = shell || name == EnsoServer.terminalName(for: id) ? terminal["pid"] as? Int : nil
        apply(terminal["foreground"] as? [String: Any], to: id)
        noteStatus(terminal["status"], for: id)
        if labels?[Self.showLabel] != nil { show(address) }
    }

    /// An agent's status as the core has it: `{app, state}` with a state of
    /// working, idle, done, blocked or error; null once cleared, and absent
    /// for a plain program. Only `working` is kept, for the sidebar's
    /// activity dots.
    private func noteStatus(_ status: Any?, for id: UUID) {
        let isWorking = (status as? [String: Any])?["state"] as? String == "working"
        if isWorking {
            working.insert(id)
        } else {
            working.remove(id)
        }
        store?.setWorking(id, isWorking)
    }

    private func apply(_ data: [String: Any]?, to id: UUID) {
        guard let data, let pid = data["pid"] as? Int else { return }
        let foreground = Foreground(
            argv: data["argv"] as? [String] ?? [],
            cwd: data["cwd"] as? String ?? "",
            pid: pid,
            name: data["name"] as? String ?? ""
        )
        guard foregrounds[id] != foreground else { return }
        foregrounds[id] = foreground
        guard let store, store.sessions.contains(where: { $0.id == id && !$0.isSleeping }) else { return }
        store.applyBoxForeground(id, workingDirectory: foreground.cwd, resolution: resolution(for: id))
    }
}
