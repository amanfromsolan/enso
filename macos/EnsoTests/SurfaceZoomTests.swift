import AppKit
import GhosttyKit
import Testing
@testable import Enso

/// Runs against real libghostty: whether a woken tab's zoom survives a
/// config update is decided in there.
@MainActor
struct SurfaceZoomTests {
    private func surfaceView(fontSize: Float?) -> GhosttySurfaceView {
        GhosttySurfaceView(
            workingDirectory: NSTemporaryDirectory(),
            environmentVariables: [:],
            initialInput: nil,
            fontSize: fontSize
        )
    }

    private func flipAppearance(of view: GhosttySurfaceView) async throws {
        let surface = try #require(view.surface)
        for scheme in [GHOSTTY_COLOR_SCHEME_DARK, GHOSTTY_COLOR_SCHEME_LIGHT, GHOSTTY_COLOR_SCHEME_DARK] {
            ghostty_surface_set_color_scheme(surface, scheme)
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @Test func wokenZoomSurvivesAppearanceChange() async throws {
        GhosttyRuntime.shared.ensureStarted()
        let configured = try #require(GhosttyRuntime.shared.configuredFontSize)
        let view = surfaceView(fontSize: configured + 9)
        defer { view.shutdown() }
        #expect(view.zoomedFontSize == configured + 9)
        try await flipAppearance(of: view)
        #expect(view.zoomedFontSize == configured + 9)
    }

    @Test func configuredSizeIsNotAZoom() async throws {
        GhosttyRuntime.shared.ensureStarted()
        let configured = try #require(GhosttyRuntime.shared.configuredFontSize)
        for size in [nil, configured] {
            let view = surfaceView(fontSize: size)
            defer { view.shutdown() }
            #expect(view.zoomedFontSize == nil)
            try await flipAppearance(of: view)
            #expect(view.zoomedFontSize == nil)
        }
    }
}
