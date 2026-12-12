import AppKit

/// ⌘Q safety net. Quitting Enso kills every live terminal, so a quit
/// request (⌘Q, app menu, or Dock) with sessions still running surfaces a
/// native confirmation alert instead of terminating outright — the user has
/// to say so. The alert runs modally, so consentsToTerminate blocks on the
/// answer and there is no async quit state to track: NSApp.terminate calls
/// applicationShouldTerminate on the same thread, and runModal doesn't
/// re-enter it.
@MainActor
final class QuitGuard {
    static let shared = QuitGuard()

    private weak var store: TerminalSessionStore?

    /// Held only so cancelling can restore focus to the live selection.
    func attach(store: TerminalSessionStore) {
        self.store = store
    }

    /// Called from applicationShouldTerminate for every quit path.
    /// Returns whether termination may proceed.
    func consentsToTerminate() -> Bool {
        // Nothing to lose, nothing to confirm.
        guard let store, !store.sessions.isEmpty else { return true }
        #if ENSO_DEVTOOLS
        // Every tab's program keeps running in Enso Server: quitting ends
        // nothing, so there is nothing to confirm.
        guard !BoxTabs.quitEndsNothing else { return true }
        #endif
        // No visible window means no place to anchor a confirmation — and it
        // covers logout/shutdown after windows close, where cancelling would
        // make macOS report that Enso interrupted shutdown.
        guard NSApp.windows.contains(where: \.isVisible) else { return true }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Quit Enso?"
        alert.informativeText = store.sessions.count == 1
            ? "This will end your terminal session and anything running in it."
            : "This will end all \(store.sessions.count) terminal sessions and anything running in them."

        // Quit stays the first button so it keeps Return and the default
        // styling — assigning it another key equivalent would replace both.
        let quit = alert.addButton(withTitle: "Quit")
        // Cancel is second, so it inherits Esc automatically.
        alert.addButton(withTitle: "Cancel")

        alert.centerOverAppWindow()

        // ⌘Q again should confirm, but the alert has no button bound to it,
        // so a monitor scoped to the modal session clicks Quit for the chord
        // (performClick ends runModal with that button's code). Everything
        // else passes through untouched — the modal loop already handles
        // Return and Esc.
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            let isQuitChord = event.modifierFlags.contains(.command)
                && event.charactersIgnoringModifiers?.lowercased() == "q"
            guard isQuitChord else { return event }
            quit.performClick(nil)
            return nil
        }
        let response = alert.runModal()
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }

        if response == .alertFirstButtonReturn {
            return true
        }
        // Cancelled: hand focus back to the terminal the alert covered.
        GhosttySurfaceManager.shared.restoreFocus(to: store.selection)
        return false
    }

    /// Records which tabs were running an agent at quit. Written on every
    /// path that actually terminates — including the no-sessions and
    /// no-window ones — because the snapshot's *presence* is what tells the
    /// next launch "clean quit" apart from "crash" (an empty tab map is
    /// itself meaningful: nothing agent-related was running).
    func writeQuitSnapshot() {
        // A read-only launch (state.json came from a newer build) knows
        // only a slice of the real tabs, so its snapshot would read as
        // "these were the only agents running" — and the omitted tabs lose
        // their clean-quit restore on the newer build's next launch. Say
        // nothing instead: absence means "crash", and every adapter's
        // fallback is conservative in the safe direction.
        guard store?.isStateReadOnly != true else { return }
        let agentsByTab = (store?.sessions ?? []).reduce(into: [UUID: String]()) { result, session in
            guard let process = session.runningProcess,
                  AgentSessionAdapterRegistry.all.contains(where: { $0.agentID == process.rawValue })
            else { return }
            result[session.id] = process.rawValue
        }
        AgentSessionStore.shared.writeQuitSnapshot(agentsByTab: agentsByTab)
    }
}

extension NSAlert {
    /// Runs the alert modally with Escape (and ⌘.) restored to the given
    /// button. AppKit gives a "Cancel" button those chords for free — but
    /// only while it has no key equivalent of its own, and the close and
    /// sleep confirmations deliberately hand Cancel the Return key so no
    /// destructive action is the default. A button holds exactly one key
    /// equivalent, so without this the dialog answers Esc with a beep and
    /// reads as stuck. Same shape as the quit guard's ⌘Q monitor: scoped
    /// to the modal session, clicking the button itself, which ends
    /// runModal with that button's code.
    @MainActor
    func runModalCancellingOnEscape(with cancel: NSButton) -> NSApplication.ModalResponse {
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            let isEscape = event.keyCode == 53
            let isCancelChord = event.modifierFlags.contains(.command)
                && event.charactersIgnoringModifiers == "."
            guard isEscape || isCancelChord else { return event }
            cancel.performClick(nil)
            return nil
        }
        let response = runModal()
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        return response
    }

    /// Centers the alert over the app window, not the screen — shared by
    /// the quit and put-to-sleep confirmations. The modal session
    /// re-centers the panel when it orders it front, so an origin set here
    /// alone can be overridden — but the main queue is drained by the
    /// modal run loop (NSModalPanelRunLoopMode is a common mode), so an
    /// async block re-asserting the origin runs right after the panel
    /// shows, after that centering. Setting it up front too keeps the
    /// panel from visibly jumping on the first frame. Call after the
    /// buttons are configured, right before runModal.
    @MainActor
    func centerOverAppWindow() {
        guard let host = NSApp.keyWindow
            ?? NSApp.mainWindow
            ?? NSApp.windows.first(where: \.isVisible) else { return }
        // The panel's frame is only meaningful once the alert has laid
        // out its content; layout() forces that before measuring.
        layout()
        let size = window.frame.size
        var origin = NSPoint(
            x: host.frame.midX - size.width / 2,
            y: host.frame.midY - size.height / 2
        )
        // Keep the dialog on the host's screen when the window hangs
        // near or off an edge.
        if let screen = (host.screen ?? NSScreen.main)?.visibleFrame {
            origin.x = min(max(origin.x, screen.minX), screen.maxX - size.width)
            origin.y = min(max(origin.y, screen.minY), screen.maxY - size.height)
        }
        window.setFrameOrigin(origin)
        DispatchQueue.main.async { [window] in
            window.setFrameOrigin(origin)
        }
    }
}

/// AppKit lifecycle hook for EnsoApp; SwiftUI has no native quit intercept.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard QuitGuard.shared.consentsToTerminate() else { return .terminateCancel }
        QuitGuard.shared.writeQuitSnapshot()
        return .terminateNow
    }
}
