import SwiftUI

/// Starts the engine the moment the process launches.
///
/// Without this, `engine.start()` hung off `.onAppear` of the popover content — and with
/// `MenuBarExtra(.window)` that content is only created on the first click
/// on the icon. The app sat idle until someone opened it: zero samples,
/// zero notifications and — worst of all — no memory of the ancestor chain, the only
/// thing that makes this need to be a resident program at all.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // `--render-screens <directory>`: tab screenshots on demo data, then exit.
        if let dir = ScreenRenderer.outputDirectory {
            ScreenRenderer.run(to: dir)
            return
        }
        // `--demo`: a fixed, made-up state for recordings — no sampling and no network.
        if CommandLine.arguments.contains("--demo") {
            Engine.shared.startDemo()
            return
        }
        Engine.shared.start()
        // Does NOTHING until the user deliberately turns it on.
        UpdateChecker.shared.startIfEnabled()
    }
}

@main
struct StrayApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    /// What is observed is the ICON STATE, not the engine. Observing the engine meant
    /// rebuilding the scene on every tick — see `MenuBarState`.
    @StateObject private var menuBar = MenuBarState.shared

    init() {
        // CLI mode: `Stray --scan` does one pass and exits, without a GUI.
        if CommandLine.arguments.contains("--scan") {
            CLI.scan()
            exit(0)
        }
        if CommandLine.arguments.contains("--footprint") {
            CLI.footprint()
            exit(0)
        }
        if CommandLine.arguments.contains("--clean") {
            CLI.cleanDryRun()
            exit(0)
        }
        if CommandLine.arguments.contains("--disk") {
            CLI.disk()
            exit(0)
        }
    }

    var body: some Scene {
        MenuBarExtra {
            RootView(engine: Engine.shared)
        } label: {
            Image(systemName: iconName)
        }
        .menuBarExtraStyle(.window)
    }

    /// A paw print: "stray" means a stray animal, so the name and the symbol say the same thing.
    /// The previous walking-figure silhouette (`figure.walk`) read in the bar like a fitness
    /// app — and in the menu bar, among nothing but geometric shapes, the paw is
    /// instantly recognizable.
    private var iconName: String {
        menuBar.alert ? "pawprint.fill" : "pawprint"
    }
}
