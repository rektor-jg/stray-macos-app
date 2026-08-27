import SwiftUI

/// Potwierdzenie ubicia — dla OBU list.
///
/// Do wersji 0.3.0 znaleziska ubijały się jednym kliknięciem, z uzasadnieniem, że obok
/// stoi powód. Dla D1 to prawda. Nie obejmuje jednak sieroty Z NAWIĄZANYMI POŁĄCZENIAMI,
/// którą `OrphanDetector` oznacza jako `.info` WŁAŚNIE dlatego, że coś z niej korzysta —
/// czyli najgroźniejsze kliknięcie w programie było jedynym, które nie pytało o zdanie.
///
/// Co pokazać, wie `KillSubject`; ta karta tylko to układa.
///
/// KARTA, nie `.sheet`. Arkusz odbiera panelowi `MenuBarExtra` klucz, przez co panel
/// się zamyka i „Anuluj" wygląda jak wyjście z aplikacji. Pokazuje ją `ModalLayer`.
///
/// Ostrzeżenie jest kalibrowane do rodzaju procesu. Jedno ogólne „czy na pewno?"
/// zostaje zignorowane po trzecim razie; „to jest twoja żywa sesja claude na ttys003
/// i przerwiesz pracę w toku" nie zostaje.
struct KillConfirmCard: View {
    let subject: KillSubject
    @ObservedObject var engine: Engine
    let dismiss: () -> Void

    private var interrupts: Bool { subject.interrupts }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: interrupts ? "exclamationmark.triangle.fill" : "xmark.octagon")
                    .font(.title3).foregroundStyle(interrupts ? .red : .orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L("kill.confirm.title", subject.title)).font(.headline)
                    Text(L("kill.confirm.subject", subject.pid, subject.kindLabel))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            // Co naprawdę zniknie. `terminateTree` idzie od liści w górę, więc korzeń
            // to nie jest cała odpowiedź — a użytkownik widzi w wierszu tylko korzeń.
            VStack(alignment: .leading, spacing: 4) {
                note("trash", subject.descendants > 0
                     ? L("kill.confirm.tree", subject.descendants + 1, byteString(subject.subtreeBytes))
                     : L("kill.confirm.single", byteString(subject.subtreeBytes)))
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
                    engine.kill(subject); dismiss()
                } label: {
                    Text(L("kill.confirm.action"))
                }
            }
        }
        .padding(14)
        .frame(width: 400)
    }

    private var warning: String? { subject.warning }

    private func note(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 5) {
            Image(systemName: symbol).font(.caption2).foregroundStyle(.secondary)
                .frame(width: 12)
            Text(text).font(.caption2).foregroundStyle(.secondary)
        }
    }
}
