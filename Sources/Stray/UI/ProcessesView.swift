import SwiftUI

struct ProcessesView: View {
    @ObservedObject var engine: Engine
    /// Potwierdzenie żyje w `RootView`, nad całym popoverem — patrz `ModalLayer`.
    @Binding var killTarget: KillSubject?

    @ViewBuilder
    var body: some View {
        let others = engine.trackedOther

        // Pusto w OBU sekcjach to jedyny przypadek, w którym ekran nie ma nic do pokazania.
        // Wcześniej brak znalezisk dawał ten sam ekran nawet przy dwunastu żywych procesach
        // agenta — użytkownik nie miał jak odróżnić „nic nie znaleziono" od „skaner nie działa".
        if engine.findings.isEmpty && others.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "checkmark.circle").font(.title2).foregroundStyle(.green)
                Text(L("proc.clean")).font(.callout)
                Text(L("proc.clean.sub", engine.trackedCount))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                    if engine.findings.isEmpty {
                        CleanBanner(watched: engine.trackedCount)
                        Divider()
                    }
                    ForEach(engine.groupedBySource) { group in
                        Section {
                            ForEach(group.findings) { finding in
                                FindingRow(finding: finding, engine: engine) { killTarget = KillSubject(finding) }
                                Divider()
                            }
                        } header: {
                            SourceHeader(group: group)
                        }
                    }
                    if !others.isEmpty {
                        Section {
                            ForEach(others) { process in
                                TrackedRow(process: process) { killTarget = KillSubject(process) }
                                Divider()
                            }
                        } header: {
                            TrackedHeader(count: others.count,
                                          bytes: others.reduce(0) { $0 + $1.rssBytes })
                        }
                    }
                }
            }
        }
    }
}

/// „Nic nie znaleziono" nad listą żywych procesów — zdanie, nie ekran.
/// Pełnoekranowa plansza w tym miejscu wypchnęłaby listę poza widok.
struct CleanBanner: View {
    let watched: Int

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle").font(.caption).foregroundStyle(.green)
            Text(L("proc.clean")).font(.caption).bold()
            Text(L("proc.clean.sub", watched)).font(.caption2).foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

struct TrackedHeader: View {
    let count: Int
    let bytes: UInt64

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "eye").font(.caption2).foregroundStyle(.secondary)
            Text(L("proc.tracked")).font(.caption).bold()
            Spacer()
            Text(L("proc.tracked.summary", count, byteString(bytes)))
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.bar)
    }
}

/// Zdrowy proces AI. Bez przycisków akcji celowo: ubijanie z listy, na której
/// wszystko jest w porządku, to zaproszenie do przerwania własnej pracy w połowie.
/// Do zabijania służą znaleziska — tam obok przycisku stoi powód.
struct TrackedRow: View {
    let process: TrackedProcess
    let requestKill: () -> Void

    private var memoryHeat: Heat { Heat.forMemory(bytes: process.rssBytes) }
    private var cpuHeat: Heat { Heat.forCPU(percent: process.cpuPercent) }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol)
                .font(.caption).foregroundStyle(.secondary).padding(.top, 2)
                .frame(width: 14)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(process.title).font(.system(.body, design: .rounded))
                    Text(verbatim: "PID \(process.pid)").font(.caption2).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    // Zawsze widoczne, także przy zerze. Kolumna, która znika przy
                    // niskich wartościach, nie daje się porównać wzrokiem między
                    // wierszami — a to jedyny powód, dla którego jest kolumną.
                    Text(cpuText)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(process.cpuPercent >= 1 ? cpuHeat.color : .secondary)
                        .frame(width: 42, alignment: .trailing)
                    Text(byteString(process.rssBytes))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(memoryHeat.color)
                        .frame(width: 62, alignment: .trailing)
                }
                HStack(spacing: 4) {
                    Text(process.kind.label).font(.caption2).foregroundStyle(.secondary)
                    if let source = process.source {
                        Text("· " + source.label)
                            .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    // Wielokropek nie jest ozdobnikiem: mówi, że kliknięcie otwiera
                    // pytanie, a nie wykonuje ubicie. Na liście, gdzie wszystko działa
                    // poprawnie, ta różnica jest całą treścią przycisku.
                    Button(L("proc.kill.ask")) { requestKill() }
                        .buttonStyle(.borderless).controlSize(.small)
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
    }

    /// Poniżej 1% pokazujemy jedno miejsce po przecinku zamiast zaokrąglać do „0%".
    /// Bezczynny proces i taki, który tyka 0,4%, to nie to samo.
    private var cpuText: String {
        if process.cpuPercent >= 1 { return String(format: "%.0f%%", process.cpuPercent) }
        if process.cpuPercent > 0.05 { return String(format: "%.1f%%", process.cpuPercent) }
        return "0%"
    }

    private var symbol: String {
        switch process.kind {
        case .cliSession:   return "terminal"
        case .desktopApp:   return "macwindow"
        case .helper:       return "gearshape"
        case .descendant:   return "arrow.turn.down.right"
        case .unattributed: return "questionmark.circle"
        }
    }
}

/// Nagłówek grupy: kto zostawił te procesy i czy nadal działa.
struct SourceHeader: View {
    let group: Engine.SourceGroup

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: group.source == nil ? "questionmark.circle" : "terminal")
                .font(.caption2)
                .foregroundStyle(group.source?.alive == true ? .orange : .secondary)
            if let s = group.source {
                Text(s.label).font(.caption).bold()
                Text(s.alive ? L("source.alive") : L("source.dead"))
                    .font(.caption2)
                    .foregroundStyle(s.alive ? .orange : .secondary)
            } else {
                Text(L("source.unknown")).font(.caption).bold()
            }
            Spacer()
            Text(L("source.summary", group.findings.count, byteString(group.reclaimBytes)))
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.bar)
    }
}

struct FindingRow: View {
    let finding: Finding
    @ObservedObject var engine: Engine
    /// Otwiera pytanie, nie wysyła sygnału — patrz `KillConfirmCard`.
    /// Ostatnie w kolejności, żeby dało się je podać jako domknięcie na końcu wywołania.
    let requestKill: () -> Void
    @State private var expanded = false
    @State private var copied = false

    private var advice: Advice {
        Advisor.advise(finding: finding, isAgentItself: AgentSignatures.isAgent(finding.title))
    }
    private var heat: Heat { Heat.forMemory(bytes: finding.reclaimBytes) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: advice.symbol)
                    .foregroundStyle(advice.color).font(.caption).padding(.top, 2)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(finding.title).font(.system(.body, design: .rounded)).bold()
                        Text(verbatim: "PID \(finding.pid)").font(.caption2).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        if finding.reclaimBytes > 0 {
                            Text(byteString(finding.reclaimBytes))
                                .font(.caption).bold().foregroundStyle(heat.color)
                        }
                    }
                    Text(finding.summary).font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 4) {
                        Text(advice.short)
                            .font(.caption2).bold().foregroundStyle(advice.color)
                        if let attribution = finding.attribution {
                            Text("· " + attribution)
                                .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                        }
                    }
                }
            }

            if expanded {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(finding.detail, id: \.self) { line in
                        Text("· " + line).font(.caption2).foregroundStyle(.secondary)
                    }
                    // Maskowane także na ekranie, nie tylko w raporcie: pole jest
                    // zaznaczalne i trafia na każdy zrzut ekranu oraz udostępniony pulpit.
                    Text(SecretMasker.mask(finding.command))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.tertiary).lineLimit(3).textSelection(.enabled)
                }
                .padding(.leading, 20)
            }

            HStack(spacing: 8) {
                Button(copied ? L("proc.copied") : L("proc.report")) {
                    engine.copyReport(finding); copied = true
                }
                .disabled(copied)
                // Wielokropek mówi, że kliknięcie otwiera pytanie, a nie ubija.
                Button(L("proc.kill.ask")) { requestKill() }
                    .disabled(!advice.actionable && advice.short == L("advice.protected"))
                Button(expanded ? L("proc.less") : L("proc.more")) { expanded.toggle() }
                Spacer()
                Menu { Button(L("proc.ignore")) { engine.ignore(finding) } }
                    label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).frame(width: 24)
            }
            .buttonStyle(.bordered).controlSize(.small).padding(.leading, 20)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }
}

func byteString(_ bytes: UInt64) -> String {
    let mb = Double(bytes) / 1_048_576
    if mb >= 1024 { return String(format: "%.1f GB", mb / 1024) }
    if mb >= 1 { return String(format: "%.0f MB", mb) }
    return String(format: "%.0f KB", Double(bytes) / 1024)
}
