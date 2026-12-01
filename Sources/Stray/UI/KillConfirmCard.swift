import SwiftUI

/// Kill confirmation — for BOTH lists.
///
/// Until version 0.3.0 findings were killed with a single click, on the grounds that the
/// reason is right next to them. For D1 that holds. It does not cover an orphan WITH ESTABLISHED
/// CONNECTIONS, which `OrphanDetector` flags as `.info` precisely because something is using it —
/// so the most dangerous click in the program was the only one that didn't ask for an opinion.
///
/// What to show is up to `KillSubject`; this card only lays it out.
///
/// A CARD, not a `.sheet`. A sheet takes the key from the `MenuBarExtra` panel, which makes the panel
/// close and "Cancel" look like quitting the app. `ModalLayer` shows it.
///
/// The warning is calibrated to the kind of process. A single generic "are you sure?"
/// gets ignored by the third time; "this is your live claude session on ttys003
/// and you will interrupt work in progress" does not.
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

            // What will really disappear. `terminateTree` goes from the leaves up, so the root
            // is not the whole answer — and the user sees only the root in the row.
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
                // Cancel is the default action on EVERY variant of this screen.
                // On a list where everything is fine, nothing destructive
                // has any business being one Enter away from execution.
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
