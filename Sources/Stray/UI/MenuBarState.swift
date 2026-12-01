import Foundation

/// Menu bar icon state — the ONLY thing the app has to show
/// while the popover is closed.
///
/// It exists as a separate object because `ObservableObject` has OBJECT granularity, not
/// property granularity: any `@Published` change invalidates every view observing
/// that object. While `StrayApp` observed `Engine`, every tick rebuilt the
/// `MenuBarExtra` scene just to draw the same paw as three seconds earlier.
///
/// Publishing happens ONLY on an actual change. The icon has two states,
/// and it changes them a few times a day — not twenty times a minute.
@MainActor
final class MenuBarState: ObservableObject {
    static let shared = MenuBarState()

    @Published private(set) var alert = false

    func update(findings: [Finding]) {
        let next = findings.contains { $0.severity == .critical || $0.severity == .warning }
        guard next != alert else { return }
        alert = next
    }
}
