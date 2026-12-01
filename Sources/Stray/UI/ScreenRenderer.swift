import AppKit
import SwiftUI

/// `Stray --render-screens <katalog>`: zapisuje każdą zakładkę popovera jako PNG.
///
/// Zrzuty do README i materiałów powstają z kodu, na danych demo — bez nagrywania
/// ekranu (które wymaga zgody systemu) i bez linii poleceń z maszyny autora.
/// Okno stoi poza ekranem; `cacheDisplay` rysuje jego zawartość do bitmapy
/// w skali ekranu, więc na Retinie wychodzi 2×.
@MainActor
enum ScreenRenderer {
    static var outputDirectory: String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--render-screens"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    private static var window: NSWindow?

    static func run(to dir: String) {
        // Zrzuty zawsze po angielsku i w ciemnym motywie — wybór języka użytkownika
        // zostaje nietknięty, bo `Localizer` zapisuje go trwale.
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

        // SwiftUI układa i rysuje w kolejnych przebiegach pętli — chwila zapasu.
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
