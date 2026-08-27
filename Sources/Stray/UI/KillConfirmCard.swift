import SwiftUI

/// Potwierdzenie ubicia procesu z listy śledzonych.
///
/// Na liście znalezisk przycisk „Ubij" działa od razu i to jest poprawne: obok stoi
/// powód, dla którego ten proces nie ma prawa dłużej żyć. Lista śledzonych jest
/// odwrotnością tamtej — wszystko na niej działa prawidłowo, a większość to sesje
/// agentów, w których użytkownik właśnie pracuje. Dlatego tu potrzebne jest zdanie,
/// nie przycisk.
///
/// KARTA, nie `.sheet`. Arkusz odbiera panelowi `MenuBarExtra` klucz, przez co panel
/// się zamyka i „Anuluj" wygląda jak wyjście z aplikacji. Pokazuje ją `ModalLayer`.
///
/// Ostrzeżenie jest kalibrowane do rodzaju procesu. Jedno ogólne „czy na pewno?"
/// zostaje zignorowane po trzecim razie; „to jest twoja żywa sesja claude na ttys003
/// i przerwiesz pracę w toku" nie zostaje.
struct KillConfirmCard: View {
    let process: TrackedProcess
    @ObservedObject var engine: Engine
    let dismiss: () -> Void

    /// Czy ubicie tego procesu przerywa pracę, którą ktoś właśnie wykonuje.
    private var interrupts: Bool {
        switch process.kind {
        case .cliSession, .desktopApp: return true
        case .helper, .descendant, .unattributed: return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: interrupts ? "exclamationmark.triangle.fill" : "xmark.octagon")
                    .font(.title3).foregroundStyle(interrupts ? .red : .orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L("kill.confirm.title", process.title)).font(.headline)
                    Text(L("kill.confirm.subject", process.pid, process.kind.label))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            // Co naprawdę zniknie. `terminateTree` idzie od liści w górę, więc korzeń
            // to nie jest cała odpowiedź — a użytkownik widzi w wierszu tylko korzeń.
            VStack(alignment: .leading, spacing: 4) {
                note("trash", process.descendants > 0
                     ? L("kill.confirm.tree", process.descendants + 1, byteString(process.subtreeBytes))
                     : L("kill.confirm.single", byteString(process.subtreeBytes)))
                note("bolt.horizontal", L("kill.confirm.signals"))
                note("checkmark.shield", L("kill.confirm.guard"))
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.3)))

            if let warning {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.caption).foregroundStyle(interrupts ? .red : .orange)
                        .frame(width: 12)
                    Text(warning).font(.caption)
                        .foregroundStyle(interrupts ? .red : .primary)
                }
            }

            HStack {
                // Anuluj jest akcją domyślną NA KAŻDYM wariancie tego ekranu.
                // Na liście, na której wszystko jest w porządku, nic destrukcyjnego
                // nie ma prawa być o jeden Enter od wykonania.
                Button(L("disk.cancel")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
                Spacer()
                Button(role: .destructive) {
                    engine.kill(process); dismiss()
                } label: {
                    Text(L("kill.confirm.action"))
                }
            }
        }
        .padding(14)
        .frame(width: 400)
    }

    private var warning: String? {
        switch process.kind {
        case .cliSession:
            return L("kill.warn.cli", process.source?.label ?? process.title)
        case .desktopApp:
            return L("kill.warn.desktop")
        case .helper:
            return L("kill.warn.helper")
        case .descendant:
            // Sesja-rodzic, która nadal żyje, po prostu uruchomi to ponownie —
            // ubicie potomka bez zatrzymania źródła jest sprzątaniem pod dywan.
            guard let source = process.source, source.alive else { return nil }
            return L("kill.warn.respawn", source.label)
        case .unattributed:
            return L("kill.warn.unattributed")
        }
    }

    private func note(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 5) {
            Image(systemName: symbol).font(.caption2).foregroundStyle(.secondary)
                .frame(width: 12)
            Text(text).font(.caption2).foregroundStyle(.secondary)
        }
    }
}
