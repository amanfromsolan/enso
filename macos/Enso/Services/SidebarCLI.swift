import AppKit

/// The app owns workspace structure. Serve one request at a time on the
/// main queue so a command sees the same tree as a user dragging a row.
@MainActor
struct SidebarCLI {
    let store: TerminalSessionStore
    let events: EnsoServerEvents
    private static var port: CFMessagePort?
    private static var current: SidebarCLI?

    static func start(store: TerminalSessionStore) {
        guard port == nil else { return }
        let home = URL(fileURLWithPath: EnsoServer.realHome)
        let directory = home.appendingPathComponent(".local/share/enso-cli")
        let session = EnsoServer.session
        guard !session.contains("/") else { return }
        // A fresh capability per launch, shared only with this user.
        let name = "com.amanchaudhary.enso.sidebar." + UUID().uuidString
        guard let local = CFMessagePortCreateLocal(nil, name as CFString, { _, _, data, _ in
            guard let request = data as Data? else { return nil }
            let reply = MainActor.assumeIsolated { SidebarCLI.current?.reply(to: request) }
            return reply.map { Unmanaged.passRetained($0 as CFData) }
        }, nil, nil) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try Data(name.utf8).write(to: directory.appendingPathComponent(session + ".port"), options: .atomic)
            port = local
            current = Self(store: store, events: .shared)
            CFMessagePortSetDispatchQueue(local, .main)
            try install(in: directory, home: home)
        } catch {
            NSLog("Enso CLI: %@", error.localizedDescription)
        }
    }

    /// Keep a copy outside the app, like enso-server: running terminals
    /// keep their PATH through a Sparkle swap. Never replace another `enso`.
    private static func install(in directory: URL, home: URL) throws {
        let fm = FileManager.default
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/enso")
        guard fm.isExecutableFile(atPath: bundled.path) else { return }
        let shimDirectory = AgentShimInstaller.shimBinDirectory
        try fm.createDirectory(at: shimDirectory, withIntermediateDirectories: true)
        let shim = shimDirectory.appendingPathComponent("enso")
        #if DEBUG
        let destination = shim
        #else
        let cli = directory.appendingPathComponent("enso")
        let destination = cli
        #endif
        if !fm.contentsEqual(atPath: bundled.path, andPath: destination.path) {
            let temp = directory.appendingPathComponent(UUID().uuidString)
            defer { try? fm.removeItem(at: temp) }
            try fm.copyItem(at: bundled, to: temp)
            guard rename(temp.path, destination.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        #if !DEBUG
        let bin = home.appendingPathComponent(".local/bin")
        let alias = bin.appendingPathComponent("enso")
        let server = bin.appendingPathComponent("enso-server")
        for link in [shim, alias] {
            if link.resolvingSymlinksInPath() == cli.resolvingSymlinksInPath() { continue }
            if (try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil {
                guard link.resolvingSymlinksInPath() == server.resolvingSymlinksInPath() else { continue }
                let temp = directory.appendingPathComponent(UUID().uuidString)
                defer { try? fm.removeItem(at: temp) }
                try fm.createSymbolicLink(at: temp, withDestinationURL: cli)
                guard rename(temp.path, link.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            } else if !fm.fileExists(atPath: link.path) {
                try fm.createSymbolicLink(at: link, withDestinationURL: cli)
            }
        }
        #endif
    }

    struct Failure: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    func reply(to data: Data) -> Data {
        do {
            let request = try JSONDecoder().decode([String].self, from: data)
            guard let cwd = request.first else { throw Failure("Missing working directory") }
            let result = try execute(Array(request.dropFirst()), cwd: cwd)
            return try JSONSerialization.data(withJSONObject: result)
        } catch {
            let message = (error as? Failure)?.message ?? error.localizedDescription
            return (try? JSONEncoder().encode(["error": message])) ?? Data()
        }
    }

    private func resolve<T: Identifiable>(_ key: String, in items: [T], kind: String,
                                          title: (T) -> String) throws -> T where T.ID == UUID {
        if let uuid = UUID(uuidString: key) {
            guard let item = items.first(where: { $0.id == uuid }) else { throw Failure("Unknown \(kind) ID: \(key)") }
            return item
        }
        let matches = items.filter { title($0) == key }
        guard let first = matches.first else { throw Failure("No \(kind) named \(key)") }
        guard matches.count == 1 else { throw Failure("Ambiguous \(kind) \(key). Use the ID from enso sidebar.") }
        return first
    }

    private func space(_ key: String) throws -> SidebarSpace {
        try resolve(key, in: store.spaces, kind: "space", title: \.name)
    }

    private func folder(_ key: String, in space: SidebarSpace?) throws -> TerminalFolder {
        try resolve(key, in: space?.allFolders ?? store.spaces.flatMap(\.allFolders), kind: "folder", title: \.title)
    }

    private func tab(_ key: String) throws -> TerminalSession {
        let tabs = store.sessions
        if let tab = tabs.first(where: {
            events.addresses[$0.id] == key || events.names[$0.id] == key || $0.serverTarget == key
        }) { return tab }
        // A stale address must never target a different tab titled "t3".
        if key.wholeMatch(of: /t[1-9][0-9bcdfghjkmnpqrstvwxyz]*/) != nil {
            throw Failure("No terminal \(key)")
        }
        return try resolve(key, in: tabs, kind: "tab", title: \.title)
    }

    private func snapshot() -> [[String: Any]] {
        var rows: [[String: Any]] = []
        for space in store.spaces {
            rows.append(["kind": "space", "id": space.id.uuidString, "name": space.name,
                         "active": space.id == store.activeSpaceID, "depth": 0])
            let tabs = Dictionary(uniqueKeysWithValues: space.sessions.map { ($0.id, $0) })
            let folders = Dictionary(uniqueKeysWithValues: space.allFolders.map { ($0.id, $0) })
            for row in flattenSidebar(space: space, collapsedFolderIDs: [], selection: nil,
                                      splitContainers: store.splitContainers) {
                var item: [String: Any] = ["id": row.id.uuidString, "space": space.id.uuidString, "depth": row.depth + 1]
                item["folder"] = row.parentFolderID?.uuidString
                if let tab = tabs[row.id] {
                    item["kind"] = "tab"
                    item["name"] = tab.title
                    item["cwd"] = tab.workingDirectory
                    item["pinned"] = row.zone == .pinned
                    item["sleeping"] = tab.isSleeping
                    item["selected"] = store.selection == tab.id
                    item["split"] = row.splitContainerID?.uuidString
                    if !tab.isSleeping {
                        item["address"] = events.addresses[row.id] ?? tab.externalTerminal?.address
                        item["terminal"] = events.names[row.id]
                    }
                } else if let folder = folders[row.id] {
                    item["kind"] = "folder"
                    item["name"] = folder.title
                    item["collapsed"] = store.collapsedFolderIDs.contains(row.id)
                }
                rows.append(item)
            }
        }
        return rows
    }

    func execute(_ args: [String], cwd: String) throws -> [String: Any] {
        if args == ["sidebar"] { return ["rows": snapshot()] }
        guard !store.isStateReadOnly else { throw Failure("This version opened your workspace read-only.") }
        guard let verb = args.first else { throw Failure("Expected a command") }
        let separator = args.firstIndex(of: "--") ?? args.endIndex
        let words = Array(args[..<separator].dropFirst())
        let command = Array(args.dropFirst(separator + 1))
        let usage = Failure("Invalid arguments. See enso sidebar --help.")
        if separator < args.endIndex && (verb != "create" || words.first != "tab" || command.isEmpty) { throw usage }
        let id: UUID
        switch verb {
        case "create":
            id = try create(words, command: command, cwd: cwd)
        case "rename" where words.count == 3 && words[0] == "space":
            id = try space(words[1]).id
            store.renameSpace(id, to: try validName(words[2]))
        case "rename" where words.count == 3 && words[0] == "folder":
            let folder = try folder(words[1], in: nil)
            id = folder.id
            store.rename(folder, to: try validName(words[2]))
        case "move" where words.count == 4 && words[0] == "folder":
            let source = try folder(words[1], in: nil)
            id = source.id
            switch words[2] {
            case "--space":
                store.moveFolder(id, toSpace: try space(words[3]).id)
            case "--folder", "--before":
                let target = try folder(words[3], in: nil)
                guard target.id != id, !source.contains(folderID: target.id) else {
                    throw Failure("A folder cannot contain itself.")
                }
                if words[2] == "--folder" { store.nestFolder(id, insideFolder: target.id) }
                else { store.insertFolder(id, beforeItem: target.id) }
            default: throw usage
            }
            store.finishSidebarMove()
        case "move" where words.count == 4 && words[0] == "space":
            id = try space(words[1]).id
            let anchor = try space(words[3]).id
            guard ["--before", "--after"].contains(words[2]),
                  let index = store.spaces.firstIndex(where: { $0.id == anchor }) else { throw usage }
            store.moveSpace(id, toIndex: index + (words[2] == "--after" ? 1 : 0))
        case "switch" where words.count == 1:
            id = try space(words[0]).id
            store.activateSpace(id)
            NSApp?.activate(ignoringOtherApps: true)
        default:
            guard let key = words.first else { throw usage }
            let tab = try tab(key)
            id = tab.id
            guard let source = store.spaces.first(where: { $0.sessions.contains { $0.id == id } }) else { throw usage }
            switch (verb, words.count) {
            case ("pin", 1):
                if !store.isPinned(id) { store.pin([id], inSpace: source.id) }
            case ("unpin", 1):
                if store.isPinned(id) { store.unpin([id], inSpace: source.id) }
            case ("rename", 2):
                store.rename(tab, to: try validName(words[1]))
            case ("move", 3), ("move", 5):
                try move(id, options: Array(words.dropFirst()))
                store.finishSidebarMove()
            case ("close", 1): store.close(sessionID: id)
            case ("sleep", 1): store.putToSleep(sessionID: id)
            case ("wake", 1): store.wake(sessionID: id)
            case ("show", 1):
                store.reveal(id)
                NSApp?.activate(ignoringOtherApps: true)
                return ["id": id.uuidString, "shown": events.addresses[id] ?? tab.serverTarget]
            default: throw usage
            }
        }
        return ["id": id.uuidString, "action": verb]
    }

    private func validName(_ input: String) throws -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw Failure("Expected a nonempty, single-line name.")
        }
        return name
    }

    private func create(_ words: [String], command: [String], cwd: String) throws -> UUID {
        let usage = Failure("Expected create space, create folder or create tab. See enso sidebar --help.")
        guard words.count >= 2 else { throw usage }
        if words[0] == "space", words.count == 2 {
            let name = try validName(words[1])
            guard !store.spaces.contains(where: { $0.name == name }) else { throw Failure("Space already exists: \(name)") }
            return store.addSpaceFromCLI(name)
        }
        guard words.count >= 3, ["folder", "tab"].contains(words[0]) else { throw usage }
        let target = try space(words[1])
        let title = try validName(words[2])
        var parent: UUID?
        var focus = false, pinned = false
        var options = words.dropFirst(3)
        while let option = options.popFirst() {
            switch option {
            case "--focus" where !focus && words[0] == "tab": focus = true
            case "--pin" where !pinned && words[0] == "tab": pinned = true
            case "--folder" where parent == nil:
                guard let key = options.popFirst() else { throw usage }
                parent = try folder(key, in: target).id
            default: throw usage
            }
        }
        if words[0] == "folder" {
            guard !target.allFolders.contains(where: { $0.title == title }) else { throw Failure("Folder already exists: \(title)") }
            return store.addFolderFromCLI(title, in: target.id, parent: parent)
        }
        let tab = TerminalSession(title: title, titleOrigin: .user, workingDirectory: cwd,
                                  accent: .cycling(index: store.sessions.count))
        let line = command.isEmpty ? nil : command.map(AgentLaunchSanitizer.shellQuoted).joined(separator: " ")
        store.addServerTab(tab, in: target.id, folder: parent, pinned: pinned, command: line)
        if focus {
            store.reveal(tab.id)
            NSApp?.activate(ignoringOtherApps: true)
        }
        return tab.id
    }

    private func move(_ id: UUID, options: [String]) throws {
        switch options[0] {
        case "--space" where options.count == 2:
            let target = try space(options[1])
            if store.isPinned(id) { store.pin([id], inSpace: target.id) }
            else { store.unpin([id], inSpace: target.id) }
        case "--folder" where options.count == 2:
            store.move([id], toFolder: try folder(options[1], in: nil).id)
        case "--space" where options.count == 4 && options[2] == "--folder":
            store.move([id], toFolder: try folder(options[3], in: space(options[1])).id)
        case "--before" where options.count == 2:
            store.insert([id], before: try tab(options[1]).id)
        case "--before-folder" where options.count == 2:
            store.insertLoosePinned([id], beforeFolder: try folder(options[1], in: nil).id)
        case "--after" where options.count == 2:
            store.insert(id, after: try tab(options[1]).id)
        default:
            throw Failure("Use --space, --folder, --before or --after.")
        }
    }
}
