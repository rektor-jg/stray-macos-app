import AppKit
import SwiftUI

/// `Stray --render-screens <directory>`: saves each popover tab as a PNG.
///
/// Screenshots for the README and other materials are produced from code, on demo data — without screen
/// recording (which requires system permission) and without command lines from the author's machine.
/// The window sits off screen; `cacheDisplay` draws its contents into a bitmap
/// at screen scale, so on Retina it comes out 2×.
@MainActor
enum ScreenRenderer {
    static var outputDirectory: String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--render-screens"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    private static var window: NSWindow?

    static func run(to dir: String) {
        // Screenshots are always in English and in the dark theme — the user's language choice
        // stays untouched, because `Localizer` persists it.
        let savedLanguage = UserDefaults.standard.string(forKey: "stray.language")
        Localizer.shared.current = .en
        NSApp.appearance = NSAppearance(named: .darkAqua)

        Engine.shared.startDemo()
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        render(Array(Tab.allCases), to: dir) {
            if let savedLanguage {
                UserDefaults.standard.set(savedLanguage, forKey: "stray.language")
            } else {
                UserDefaults.standard.removeObject(forKey: "stray.language")
            }
            NSApp.terminate(nil)
        }
    }

    private static func render(_ tabs: [Tab], to dir: String, done: @escaping () -> Void) {
        guard let tab = tabs.first else { return done() }

        let root = RootView(engine: .shared, initialTab: tab)
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)

        let w = NSWindow(contentRect: host.frame, styleMask: [.borderless],
                         backing: .buffered, defer: false)
        w.appearance = NSAppearance(named: .darkAqua)
        w.contentView = host
        w.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        w.orderFrontRegardless()
        window = w

        // SwiftUI lays out and draws over successive run loop passes — leave a moment of slack.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            host.layoutSubtreeIfNeeded()
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                let url = URL(fileURLWithPath: dir).appendingPathComponent("\(tab.rawValue).png")
                try? rep.representation(using: .png, properties: [:])?.write(to: url)
                print("zapisano: \(url.path)")
            }
            w.orderOut(nil)
            render(Array(tabs.dropFirst()), to: dir, done: done)
        }
    }
}
