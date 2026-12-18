import Foundation

// The client-side `enso` entry point. Runtime commands exec enso-server
// with their original stdin/stdout, arguments and exit status.
let usage = """
Enso sidebar (requires the app):
  enso sidebar [--json]                       List spaces, folders and tabs in order
  enso create space <name>
  enso create folder <space> <name> [--folder <parent>]
  enso create tab <space> <name> [--folder <folder>] [--pin] [--focus] [-- <program> <args>...]
  enso pin|unpin <tab>
  enso rename <tab> <title>
  enso rename space|folder <id-or-name> <name>
  enso move <tab> --space <space> [--folder <folder>]
  enso move <tab> --folder <folder>
  enso move <tab> --before|--after <other-tab>
  enso move <tab> --before-folder <folder>
  enso move folder <folder> --space <space> | --folder <parent> | --before <folder>
  enso move space <space> --before|--after <other-space>
  enso show|sleep|wake|close <tab>             Close also stops a pinned tab
  enso switch <space>

Use a terminal address (t7), terminal name, unique title or sidebar UUID.
Use --session enso-next or --session enso before the command to select a channel.
"""

let env = ProcessInfo.processInfo.environment
let home = URL(fileURLWithPath: env["HOME"] ?? NSHomeDirectory())
let directory = home.appendingPathComponent(".local/share/enso-cli")
let server = home.appendingPathComponent(".local/bin/enso-server").path
var args = Array(CommandLine.arguments.dropFirst())
var json = isatty(STDOUT_FILENO) == 0

func fail(_ message: String) -> Never {
    if json, let data = try? JSONEncoder().encode(["error": message]) {
        FileHandle.standardError.write(data + Data([10]))
    } else {
        FileHandle.standardError.write(Data("enso: \(message)\n".utf8))
    }
    exit(1)
}

func connect(_ session: String) -> CFMessagePort? {
    guard !session.contains("/"),
          let name = try? String(contentsOf: directory.appendingPathComponent(session + ".port"), encoding: .utf8),
          name.hasPrefix("com.amanchaudhary.enso.sidebar.") else { return nil }
    return CFMessagePortCreateRemote(nil, name as CFString)
}

var session = env["ENSO_SESSION"]
if args.first == "--session" {
    guard args.count >= 2, !args[1].isEmpty else { fail("Expected --session <name>") }
    session = args[1]
    args.removeFirst(2)
    for key in ["ENSO_SOCKET", "ENSO_TERMINAL_ID", "ENSO_TERMINAL_SOCKET", "ENSO_SCOPE"] { unsetenv(key) }
}
let verb = args.drop(while: { $0 == "--json" }).first ?? ""
let sidebar = ["sidebar", "create", "pin", "unpin", "rename", "move", "show", "sleep", "wake", "close", "switch"]
if sidebar.contains(verb) {
    let end = args.firstIndex(of: "--") ?? args.count
    let options = args[..<end]
    if options.contains("--help") || options.contains("-h") {
        print(usage)
        exit(0)
    }
    json = json || options.contains("--json")
    args = options.filter { $0 != "--json" } + args[end...]
}
if session == nil, env["ENSO_TERMINAL_ID"] == nil {
    let running = ["enso", "enso-next"].filter { connect($0) != nil }
    if running.count == 1 { session = running[0] }
    if running.count > 1, !["", "--help", "-h", "-V", "--version", "--skill"].contains(verb) {
        fail("Both channels are open. Specify --session enso or --session enso-next.")
    }
}
if let session { setenv("ENSO_SESSION", session, 1) }

if !sidebar.contains(verb) {
    if ["--help", "-h", "--skill"].contains(verb) || (args.isEmpty && !json) {
        FileHandle.standardOutput.write(Data((usage + "\n\n").utf8))
    }
    let argv = ([server] + args).map { strdup($0) } + [nil]
    argv.withUnsafeBufferPointer { _ = execv(server, $0.baseAddress!) }
    fail("Could not run \(server): \(String(cString: strerror(errno)))")
}

guard let session, let port = connect(session) else {
    fail("No Enso app is listening for \(session ?? "this session"). Open Enso or select --session <name>.")
}
let request = try JSONEncoder().encode([FileManager.default.currentDirectoryPath] + args)
func send() -> [String: Any] {
    var result: Unmanaged<CFData>?
    let status = CFMessagePortSendRequest(port, 1, request as CFData, 2, 10,
                                          CFRunLoopMode.defaultMode.rawValue, &result)
    guard status == kCFMessagePortSuccess, let data = result?.takeRetainedValue(),
          let reply = try? JSONSerialization.jsonObject(with: data as Data) as? [String: Any] else {
        fail("No response from Enso. Check enso sidebar before retrying.")
    }
    return reply
}
var reply = send()
// `enso run --bg` can return just before the app receives `created`.
// Only retry lookups that failed before any mutation.
for _ in 0..<10 {
    guard let error = reply["error"] as? String, error.hasPrefix("No terminal ") else { break }
    usleep(50_000)
    reply = send()
}
if let error = reply["error"] as? String { fail(error) }
if json {
    let data = try JSONSerialization.data(withJSONObject: reply, options: [.withoutEscapingSlashes])
    FileHandle.standardOutput.write(data + Data([10]))
} else if let rows = reply["rows"] as? [[String: Any]] {
    for row in rows {
        let indent = String(repeating: "  ", count: row["depth"] as? Int ?? 0)
        let kind = row["kind"] as? String ?? ""
        let current = row["selected"] as? Bool == true || row["active"] as? Bool == true
        let id = row["address"] as? String ?? row["id"] as? String ?? ""
        let flags = ["pinned", "sleeping"].filter { row[$0] as? Bool == true }.joined(separator: ", ")
        let name = (row["name"] as? String ?? "").components(separatedBy: .controlCharacters).joined()
        print("\(indent)\(current ? "*" : " ") \(kind)  \(name)  \(id)\(flags.isEmpty ? "" : "  [\(flags)]")")
    }
} else if let shown = reply["shown"] as? String {
    print("\(shown) is in front in Enso")
} else if let id = reply["id"] as? String {
    print(id)
}
