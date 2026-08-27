import Foundation

/// Stan ikony w pasku menu — JEDYNA rzecz, którą aplikacja musi pokazywać,
/// gdy popover jest zamknięty.
///
/// Istnieje jako osobny obiekt, bo `ObservableObject` ma ziarnistość OBIEKTU, nie
/// właściwości: dowolna zmiana `@Published` unieważnia każdy widok obserwujący
/// ten obiekt. Dopóki `StrayApp` obserwował `Engine`, każdy takt przebudowywał scenę
/// `MenuBarExtra`, żeby narysować tę samą łapę co trzy sekundy wcześniej.
///
/// Publikacja następuje WYŁĄCZNIE przy faktycznej zmianie. Ikona ma dwa stany,
/// a zmienia je kilka razy dziennie — nie dwadzieścia razy na minutę.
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
