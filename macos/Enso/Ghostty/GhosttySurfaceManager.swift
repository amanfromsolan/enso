import AppKit

/// Keeps one live GhosttySurfaceView per session so switching sessions in
/// the sidebar reattaches the same running shell instead of spawning a new one.
@MainActor
final class GhosttySurfaceManager {
    static let shared = GhosttySurfaceManager()

    private var views: [TerminalSession.ID: GhosttySurfaceView] = [:]

    #if ENSO_DEVTOOLS
    /// Space switch test: what a session's new surface types at spawn, when it
    /// has no restore of its own. Empty unless the test's load is running.
    var devInitialInput: [TerminalSession.ID: String] = [:]
    #endif

    private init() {}

    func view(for session: TerminalSession, fontSize: Float? = nil) -> GhosttySurfaceView {
        if let existing = views[session.id] {
            return existing
        }
        // Agent-session persistence: every surface gets the shim env (so
        // claude/codex launches are recorded), and a tab whose agent was
        // running at quit — or when the tab was put to sleep — types its
        // restore command (a conversation resume or a fresh relaunch) into
        // the fresh PTY. The launch path answers first; a sleeping tab is
        // excluded from it and falls through to its wake restore.
        let agentStore = AgentSessionStore.shared
        let restore = agentStore.consumeRestore(forTab: session.id)
            ?? agentStore.consumeWakeRestore(forTab: session.id)
        // ENSO_TAB_ID is the tab's core identity marker and is injected on
        // EVERY surface, unconditionally — agent-session persistence gates
        // on ENSO_SESSIONS_DIR (via spawnEnvironment), never on this.
        // ForegroundProcessResolver needs the marker to find this tab's
        // shell among the app's descendants (libghostty never exposes the
        // shell pid).
        var environment = agentStore.spawnEnvironment(forTab: session.id)
        var initialInput = restore.map {
            agentStore.resumeInput(for: $0, currentWorkingDirectory: session.workingDirectory)
        }
        #if ENSO_DEVTOOLS
        if initialInput == nil {
            initialInput = devInitialInput.removeValue(forKey: session.id)
        }
        #endif
        environment[ForegroundProcessResolver.sessionMarkerKey] = ForegroundProcessResolver.marker(forTab: session.id)
        var command: String?
        #if ENSO_DEVTOOLS
        if BoxTabs.allTabs { BoxTabs.mark(session.id) }
        if BoxTabs.isBox(session.id), let attach = BoxTabs.attachCommand() {
            // Box tab: the program lives in herdr-core and the surface only
            // attaches. A terminal that is still running needs nothing typed;
            // a missing one (reboot, slept tab) starts fresh, and what is
            // typed here reaches its new shell through the attach.
            command = attach
            if BoxTabs.isLive(session.id) { initialInput = nil }
            environment.merge(BoxTabs.environment(for: session)) { _, box in box }
        }
        #endif
        let view = GhosttySurfaceView(
            workingDirectory: session.workingDirectory,
            environmentVariables: environment,
            initialInput: initialInput,
            command: command,
            fontSize: fontSize
        )
        views[session.id] = view
        return view
    }

    /// The live view for a session, if one was already created.
    func existingView(for sessionID: TerminalSession.ID) -> GhosttySurfaceView? {
        views[sessionID]
    }

    /// The live font size of a session's surface, nil when no surface
    /// exists (or it runs at the config default). Read at sleep time so
    /// the wake can respawn at the same zoom.
    func fontSize(for sessionID: TerminalSession.ID) -> Float? {
        views[sessionID]?.currentFontSize
    }

    /// Hands the keyboard back to a session's terminal after a modal or
    /// inline rename steals first responder. Without this, Return keeps
    /// routing to whatever default-action button SwiftUI last resolved
    /// instead of reaching the shell. Deferred one runloop turn so SwiftUI
    /// finishes tearing down the field or sheet that currently holds focus.
    func restoreFocus(to sessionID: TerminalSession.ID?) {
        guard let sessionID else { return }
        DispatchQueue.main.async {
            guard let surface = self.views[sessionID] else { return }
            surface.window?.makeFirstResponder(surface)
        }
    }

    func closeSurface(for sessionID: TerminalSession.ID) {
        guard let view = views.removeValue(forKey: sessionID) else { return }
        view.removeFromSuperview()
        view.shutdown()
    }
}
