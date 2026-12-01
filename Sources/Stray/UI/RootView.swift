import SwiftUI

/// Modal WEWNĄTRZ popovera, świadomie zamiast `.sheet`.
///
/// `MenuBarExtra(.window)` pokazuje zawartość w panelu, który zamyka się w chwili,
/// gdy przestaje być oknem kluczowym. `.sheet` tworzy osobne okno i tym samym odbiera
/// panelowi klucz — panel znika, a po zamknięciu arkusza nie ma już do czego wrócić.
/// Z perspektywy użytkownika wygląda to tak, jakby „Anuluj" wyrzucało z aplikacji.
///
/// Dlatego potwierdzenia w tym programie NIE są arkuszami. Żyją w tej samej warstwie
/// co reszta popovera i nie dotykają fokusu okna.
struct ModalLayer<Content: View>: View {
    let dismiss: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        ZStack {
            // Kliknięcie obok = anulowanie. Zasłona przechwytuje też kliknięcia
            // w spód, żeby nie dało się nacisnąć „Ubij" na wierszu pod pytaniem.
            Rectangle().fill(.black.opacity(0.35))
                .contentShape(Rectangle())
                .onTapGesture { dismiss() }
            content
                // Kolor JAWNIE KRYJĄCY, nie `.background`.
                //
                // `.background` jako `ShapeStyle` dziedziczy tło okna, a panel
                // `MenuBarExtra` jest przezroczysty (vibrancy) — karta przejmowała
                // jego półprzezroczystość i przez ostrzeżenie o nieodwracalnym
                // ubiciu procesu prześwitywała lista pod spodem.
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

    /// `initialTab` istnieje dla `ScreenRenderer` — w aplikacji zawsze startuje Przegląd.
    init(engine: Engine, initialTab: Tab = .overview) {
        self.engine = engine
        _tab = State(initialValue: initialTab)
    }

    var body: some View {
        ZStack {
            popover
            // Potwierdzenia leżą TU, nad całym popoverem, a nie w zakładce —
            // inaczej da się przełączyć kartę z otwartym pytaniem i zostawić je wiszące.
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
            // Jedyne miejsce, gdzie jest miejsce na ustawienia — i jedyne, którego potrzebują.
            Menu {
                Picker(L("app.language"), selection: $localizer.current) {
                    ForEach(Lang.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Divider()
                // Domyślnie wyłączone. To jedyny przełącznik w aplikacji, który
                // decyduje o tym, czy binarka w ogóle odezwie się do sieci.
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
            // Narzędzie do łapania żarłoków musi publicznie pokazywać własny rachunek.
            Text(L("app.selfcost", engine.selfCostMillis))
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }
}
