import SwiftUI

/// Confirmation screen. Deliberately verbose: this is the only place in the app
/// where a click does something that can't be undone by a restart.
///
/// A CARD, not a `.sheet` — and this is not a matter of taste. `MenuBarExtra(.window)` closes
/// its panel when it stops being the key window, and a sheet takes that key away.
/// The effect: "Cancel" looked like quitting the app. `ModalLayer` shows it.
struct DeleteConfirmCard: View {
    let items: [DiskItem]
    @ObservedObject var engine: Engine
    let dismiss: () -> Void

    private var total: UInt64 {
        items.reduce(0) { $0 + $1.deletableBytes }
    }
    private var touchesScratchpads: Bool {
        items.contains { DiskActions.isScratchpadRoot($0.path) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "trash").font(.title3).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L("disk.confirm.title", items.count)).font(.headline)
                    Text(L("disk.confirm.total", byteString(total)))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(items) { item in
                        HStack(spacing: 6) {
                            Circle().fill(item.confidence.color).frame(width: 5, height: 5)
                            Text(item.displayName)
                                .font(.caption).lineLimit(1).truncationMode(.head)
                            Spacer(minLength: 4)
                            Text(byteString(item.deletableBytes))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(maxHeight: 150)
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.3)))

            VStack(alignment: .leading, spacing: 4) {
                note("arrow.uturn.backward", L("disk.confirm.trash"))
                note("checkmark.shield", L("disk.confirm.revalidate"))
                if touchesScratchpads {
                    note("person.fill.checkmark", L("disk.confirm.scratchpad"))
                }
            }

            HStack {
                Button(L("disk.cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                // Permanent deletion is tucked into a menu, not next to the main button —
                // we don't want it to be possible to hit it by mistake.
                Menu {
                    Button(L("disk.deleteperm"), role: .destructive) {
                        engine.deleteDisk(items, permanent: true); dismiss()
                    }
                } label: {
                    Text(L("disk.deleteperm")).font(.caption)
                }
                .menuStyle(.borderlessButton).fixedSize()

                Button {
                    engine.deleteDisk(items, permanent: false); dismiss()
                } label: {
                    Text(L("disk.trash"))
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .frame(width: 420)
    }

    private func note(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 5) {
            Image(systemName: symbol).font(.caption2).foregroundStyle(.secondary)
                .frame(width: 12)
            Text(text).font(.caption2).foregroundStyle(.secondary)
        }
    }
}
