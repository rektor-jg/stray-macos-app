import SwiftUI

struct ProcessesView: View {
    @ObservedObject var engine: Engine
    /// The confirmation lives in `RootView`, above the whole popover — see `ModalLayer`.
    @Binding var killTarget: KillSubject?

    @ViewBuilder
    var body: some View {
        let others = engine.trackedOther

        // Empty in BOTH sections is the only case where the screen has nothing to show.
        // Previously having no findings gave the same screen even with twelve live agent
        // processes — the user had no way to tell "nothing found" from "the scanner isn't working".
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

/// "Nothing found" above the list of live processes — a sentence, not a screen.
/// A full-screen placeholder here would push the list out of view.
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

/// A healthy AI process. Deliberately no action buttons: killing from a list where
/// everything is fine is an invitation to interrupt your own work midway.
/// Findings are for killing — there the reason stands next to the button.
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
                    // Always visible, even at zero. A column that disappears at
                    // low values can't be compared by eye across
                    // rows — and that is the only reason it is a column.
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
                    // The ellipsis is not decoration: it says that a click opens
                    // a question and doesn't perform the kill. On a list where everything works
                    // correctly, that difference is the entire content of the button.
                    Button(L("proc.kill.ask")) { requestKill() }
                        .buttonStyle(.borderless).controlSize(.small)
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
    }

    /// Below 1% we show one decimal place instead of rounding to "0%".
    /// An idle process and one ticking at 0.4% are not the same thing.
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

/// Group header: who left these processes and whether it is still running.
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
    /// Opens a question, doesn't send a signal — see `KillConfirmCard`.
    /// Last in order, so it can be passed as a trailing closure at the end of the call.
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
                    // Masked on screen too, not only in the report: the field is
                    // selectable and ends up in every screenshot and shared desktop.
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
                // The ellipsis says that a click opens a question and doesn't kill.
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
