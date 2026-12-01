import SwiftUI

/// A modal INSIDE the popover, deliberately instead of `.sheet`.
///
/// `MenuBarExtra(.window)` shows its content in a panel that closes the moment
/// it stops being the key window. `.sheet` creates a separate window and thereby takes
/// the key from the panel — the panel disappears, and after the sheet closes there is nothing to return to.
/// From the user's perspective it looks as if "Cancel" kicks you out of the app.
///
/// That is why confirmations in this program are NOT sheets. They live in the same layer
/// as the rest of the popover and don't touch window focus.
struct ModalLayer<Content: View>: View {
    let dismiss: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        ZStack {
            // A click outside = cancel. The scrim also intercepts clicks
            // on what's underneath, so you can't press "Kill" on the row under the question.
            Rectangle().fill(.black.opacity(0.35))
                .contentShape(Rectangle())
                .onTapGesture { dismiss() }
            content
                // A color that is EXPLICITLY OPAQUE, not `.background`.
                //
                // `.background` as a `ShapeStyle` inherits the window background, and the
                // `MenuBarExtra` panel is transparent (vibrancy) — the card picked up
                // its translucency, and the list underneath showed through the warning about
                // the irreversible kill of a process.
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color(nsColor: .windowBackgroundColor))
                )
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
                .shadow(color: .black.opacity(0.35), radius: 20, y: 6)
                .padding(10)
        }
    }
}

enum Tab: String, CaseIterable {
    case overview, processes, disk

    var title: String {
        switch self {
        case .overview:  return L("tab.overview")
        case .processes: return L("tab.processes")
        case .disk:      return L("tab.disk")
        }
    }

    var symbol: String {
        switch self {
        case .overview:  return "chart.bar.fill"
        case .processes: return "cpu"
        case .disk:      return "internaldrive"
        }
    }
}

struct RootView: View {
    @ObservedObject var engine: Engine
    @ObservedObject private var localizer = Localizer.shared
    @ObservedObject private var updates = UpdateChecker.shared
    @State private var tab: Tab
    @State private var killTarget: KillSubject?
    @State private var pendingDeletion: [DiskItem]?

    /// `initialTab` exists for `ScreenRenderer` — in the app, Overview always starts first.
    init(engine: Engine, initialTab: Tab = .overview) {
        self.engine = engine
        _tab = State(initialValue: initialTab)
    }

    var body: some View {
        ZStack {
            popover
            // Confirmations live HERE, above the whole popover, and not in a tab —
            // otherwise you could switch tabs with a question open and leave it dangling.
            if let subject = killTarget {
                ModalLayer(dismiss: { killTarget = nil }) {
                    KillConfirmCard(subject: subject, engine: engine) { killTarget = nil }
                }
            } else if let items = pendingDeletion {
                ModalLayer(dismiss: { pendingDeletion = nil }) {
                    DeleteConfirmCard(items: items, engine: engine) { pendingDeletion = nil }
                }
            }
        }
        .frame(width: 460)
        .id(localizer.current)
    }

    private var popover: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Picker("", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { t in
                    Label(t.title, systemImage: t.symbol).tag(t)
                }
            }
            .pickerStyle(.segmented)
            .labelStyle(.titleAndIcon)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()

            Group {
                switch tab {
                case .overview:  OverviewView(engine: engine, killTarget: $killTarget)
                case .processes: ProcessesView(engine: engine, killTarget: $killTarget)
                case .disk:      DiskView(engine: engine, pendingDeletion: $pendingDeletion)
                }
            }
            .frame(height: 430)

            Divider()
            footer
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: engine.criticalCount > 0 ? "pawprint.fill" : "pawprint")
                .foregroundStyle(engine.criticalCount > 0 ? .red : .secondary)
            Text("Stray").font(.headline)
            if engine.criticalCount > 0 {
                Text("\(engine.criticalCount)")
                    .font(.caption2).bold().foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill(.red))
            }
            Spacer()
            // The only place with room for settings — and the only one they need.
            Menu {
                Picker(L("app.language"), selection: $localizer.current) {
                    ForEach(Lang.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Divider()
                // Off by default. This is the only switch in the app that
                // decides whether the binary talks to the network at all.
                Toggle(L("app.updates"), isOn: $updates.isEnabled)
                Text(L("app.updates.note")).font(.caption2)
                Divider()
                Button(L("app.quit")) { NSApplication.shared.terminate(nil) }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton).frame(width: 28).foregroundStyle(.secondary)
        }
        .padding(12)
    }

    private var footer: some View {
        HStack {
            Text(L("app.tracked", engine.trackedCount))
                .font(.caption2).foregroundStyle(.secondary)
            if let update = updates.available {
                Link(destination: update.url) {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.down.circle").font(.caption2)
                        Text(L("update.available", update.version)).font(.caption2)
                    }
                }
                .foregroundStyle(.blue)
            }
            Spacer()
            // A tool for catching hogs has to publicly show its own bill.
            Text(L("app.selfcost", engine.selfCostMillis))
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }
}
