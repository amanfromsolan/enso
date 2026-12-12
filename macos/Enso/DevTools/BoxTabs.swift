#if ENSO_DEVTOOLS
import AppKit
import Foundation
import GhosttyKit

/// Drives the app without a pointer, for scripted checks of server tabs.
@MainActor
enum BoxTabs {
    // MARK: Driving the experiment without a pointer

    private static var launchChecked = false
    private static var shotSource: DispatchSourceSignal?
    private static var commandSource: DispatchSourceSignal?

    /// Starts the event stream. `-EnsoBoxShot <path>` writes a PNG of the main window there on every
    /// SIGUSR1, so a script can look at the window without screen access.
    static func runLaunchArguments(store: TerminalSessionStore) {
        guard !launchChecked else { return }
        launchChecked = true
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
#endif
