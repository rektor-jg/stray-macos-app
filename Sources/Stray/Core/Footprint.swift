import Foundation

/// The current AI footprint on the system — the state right now.
struct LiveFootprint: Sendable {
    var agentProcesses: Int = 0        // the agent binaries themselves (all kinds)
    var cliSessions: Int = 0           // real terminal sessions — these are the ones that leave orphans
    var desktopProcesses: Int = 0      // the desktop app and its helper processes
    var helperProcesses: Int = 0       // bridges, XPC, crashpad
    var descendantProcesses: Int = 0   // their live subtrees
    var unattributed: Int = 0          // orphans from before Stray started — origin unknown
    var cpuPercent: Double = 0
    var rssBytes: UInt64 = 0
    var unattributedRSSBytes: UInt64 = 0

    var totalProcesses: Int { agentProcesses + descendantProcesses }
}

/// A single process on the tracked list — the contents of the "Processes" tab below the findings.
///
/// It is created in the ledger rather than beside it, because the question "is this AI" must be
/// answered by a single place in the program. A second, parallel classification would drift apart from the numbers
/// on the Overview the first time the rules change — and nobody would notice,
/// because both would look credible.
struct TrackedProcess: Identifiable, Sendable {
    enum Kind: Sendable {
        case cliSession, desktopApp, helper, descendant, unattributed

        var label: String {
            switch self {
            case .cliSession:    return L("proc.kind.cli")
            case .desktopApp:    return L("proc.kind.desktop")
            case .helper:        return L("proc.kind.helper")
            case .descendant:    return L("proc.kind.descendant")
            case .unattributed:  return L("proc.kind.unattributed")
            }
        }
    }

    let pid: Int32
    let title: String
    let kind: Kind
    /// Exactly the bytes the ledger added to the total on the Overview: the process's own RSS
    /// for AI processes, the subtree RSS for unattributed orphans. That way the rows
    /// add up to the number shown one level up, instead of being a third version of the truth.
    let rssBytes: UInt64
    let cpuPercent: Double
    let source: SessionSource?

    /// Start time — a guard against PID recycling when killing.
    ///
    /// Between the sample and the click the process may have died, and the kernel may have handed out the same number
    /// to something entirely different. Without this field, killing from the list would mean killing
    /// whatever happens to hold that PID.
    let startedAt: Date
    /// The subtree, because `terminateTree` kills the ROOT ALONG WITH ITS DESCENDANTS.
    /// The confirmation screen has to show what will really disappear, not just the root.
    let descendants: Int
    let subtreeBytes: UInt64

    var id: Int32 { pid }
}

/// A daily summary. Kept on disk, because agent sessions come and go,
/// and the question "how much did this cost me today" only makes sense with a memory longer than one session.
struct DailyFootprint: Codable, Sendable {
    var day: String
    var cpuSeconds: Double = 0
    var peakRSSBytes: UInt64 = 0
    var maxProcesses: Int = 0
    var killedProcesses: Int = 0
    var reclaimedBytes: UInt64 = 0
    var reclaimedDiskBytes: UInt64 = 0

    /// How many seconds of this day Stray ACTUALLY observed the system.
    ///
    /// Without this field the UI said "cumulative since midnight", which is untrue
    /// if the app started at six p.m. A tool that claims AI ate
    /// 0.2 h of CPU today while omitting that it had only been watching for ten minutes misleads
    /// exactly as much as an inflated number does.
    var observedSeconds: Double = 0

    var cpuHours: Double { cpuSeconds / 3600 }

    /// What fraction of the day is actually covered by measurement.
    var coverage: Double {
        let elapsed = Date().timeIntervalSince(Calendar.current.startOfDay(for: Date()))
        return elapsed > 0 ? min(1, observedSeconds / elapsed) : 0
    }

    init(day: String) { self.day = day }

    /// Manual decoding, because `reclaimedDiskBytes` was added later,
    /// and there are already files on disk without that key.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        day = try c.decode(String.self, forKey: .day)
        cpuSeconds = try c.decodeIfPresent(Double.self, forKey: .cpuSeconds) ?? 0
        peakRSSBytes = try c.decodeIfPresent(UInt64.self, forKey: .peakRSSBytes) ?? 0
        maxProcesses = try c.decodeIfPresent(Int.self, forKey: .maxProcesses) ?? 0
        killedProcesses = try c.decodeIfPresent(Int.self, forKey: .killedProcesses) ?? 0
        reclaimedBytes = try c.decodeIfPresent(UInt64.self, forKey: .reclaimedBytes) ?? 0
        reclaimedDiskBytes = try c.decodeIfPresent(UInt64.self, forKey: .reclaimedDiskBytes) ?? 0
        observedSeconds = try c.decodeIfPresent(Double.self, forKey: .observedSeconds) ?? 0
    }
}

/// The AI footprint ledger. Accumulates the CPU time increments of processes attributed to agents.
///
/// A methodological note: we count ONLY processes whose origin we know —
/// agent binaries and their descendants with a recorded ancestry chain. Processes that were orphaned
/// before Stray started land in a separate "unattributed" bucket and are never added
/// to the AI footprint. An inflated number would be worse than no number.
final class FootprintLedger {
    private(set) var today: DailyFootprint
    private(set) var live = LiveFootprint()
    /// The latest snapshot of tracked processes, sorted by memory.
    private(set) var tracked: [TrackedProcess] = []
    private var history: [String: DailyFootprint]
    private var lastCPU: [Int32: UInt64] = [:]
    private var ticksSinceSave = 0

    /// A cache of labels — the shortened name and the session source.
    ///
    /// `Titles.source` makes two syscalls per process (whether the session is alive, on which terminal),
    /// and the list is recomputed every 3 s. MEASURED: with 15 AI processes this cost
    /// +4.2 ms per tick — more than the entire scan of 500 processes (3.3 → 7.5 ms).
    ///
    /// "claude · ttys003" does not change between ticks, so we refresh it once every 30 s.
    /// The findings path does NOT use this cache and computes the source fresh,
    /// so the delay affects only the label, never the alarm.
    private struct Labels { let title: String; let source: SessionSource? }
    private var labels: [Int32: Labels] = [:]
    private var labelTicks = 0
    private static let labelRefreshTicks = 10
    private let ownPID = getpid()
    private let url: URL

    init() {
        let dir = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Stray", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("footprint.json")

        let loaded = (try? Data(contentsOf: url))
            .flatMap { try? JSONDecoder().decode([String: DailyFootprint].self, from: $0) } ?? [:]
        history = loaded
        let key = Self.dayKey()
        today = loaded[key] ?? DailyFootprint(day: key)
    }

    static func dayKey(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    /// Called after every sample.
    func record(windows: [ProcWindow]) {
        var snapshot = LiveFootprint()
        var list: [TrackedProcess] = []

        labelTicks += 1
        if labelTicks >= Self.labelRefreshTicks {
            labels.removeAll(keepingCapacity: true)
            labelTicks = 0
        }

        for w in windows {
            // Stray never counts itself into the AI footprint it measures.
            //
            // Launched from an agent's terminal, it inherits `CLAUDECODE` like any other
            // descendant and was counted as an AI process — i.e. it added its own ~80 MB
            // to somebody else's bill. Its own cost has a separate, more honest place: the footer.
            guard w.meta.pid != ownPID else { continue }

            let isAgent = AgentSignatures.isAgent(name: w.meta.name, command: w.meta.command)
            let isDescendant = w.meta.agentEnv != nil || w.meta.agentSession != nil

            guard isAgent || isDescendant else {
                // An orphan with no known parent — a separate bucket, never added to AI.
                if w.isOrphan && w.meta.isOrphanableDevTool {
                    snapshot.unattributed += 1
                    snapshot.unattributedRSSBytes += w.subtreeRSS
                    list.append(entry(w, kind: .unattributed, rss: w.subtreeRSS))
                }
                continue
            }

            let kind: TrackedProcess.Kind
            if isAgent {
                snapshot.agentProcesses += 1
                switch AgentSignatures.kind(name: w.meta.name, command: w.meta.command, tty: w.meta.tty) {
                case .cliSession: snapshot.cliSessions += 1;   kind = .cliSession
                case .desktopApp: snapshot.desktopProcesses += 1; kind = .desktopApp
                case .helper, .none: snapshot.helperProcesses += 1; kind = .helper
                }
            } else {
                snapshot.descendantProcesses += 1
                kind = .descendant
            }
            // The Overview and the CLI describe this number as "NOW", so it has to be computed
            // from the latest sample, not averaged over six minutes of history.
            snapshot.cpuPercent += w.recentCPUPercent
            snapshot.rssBytes += w.latest?.rss ?? 0
            list.append(entry(w, kind: kind, rss: w.latest?.rss ?? 0))

            // CPU time increment since the last sample
            if let now = w.latest?.cpuNanos {
                if let before = lastCPU[w.meta.pid], now >= before {
                    today.cpuSeconds += Double(now - before) / 1_000_000_000
                }
                lastCPU[w.meta.pid] = now
            }
        }

        // clean up after processes that no longer exist
        let alive = Set(windows.map(\.meta.pid))
        lastCPU = lastCPU.filter { alive.contains($0.key) }

        today.observedSeconds += Sampler.interval
        ticksSinceSave += 1
        if ticksSinceSave >= 20 { save(); ticksSinceSave = 0 }   // ~once a minute

        today.peakRSSBytes = max(today.peakRSSBytes, snapshot.rssBytes)
        today.maxProcesses = max(today.maxProcesses, snapshot.totalProcesses)
        live = snapshot
        // The biggest consumer on top — the only ordering in which the list
        // answers the question "what do I shut down first".
        tracked = list.sorted { $0.rssBytes > $1.rssBytes }
        rolloverIfNeeded()
    }

    private func entry(_ w: ProcWindow, kind: TrackedProcess.Kind, rss: UInt64) -> TrackedProcess {
        let label = labels[w.meta.pid] ?? {
            let fresh = Labels(title: Titles.short(for: w.meta), source: Titles.source(for: w.meta))
            labels[w.meta.pid] = fresh
            return fresh
        }()
        return TrackedProcess(
            pid: w.meta.pid,
            title: label.title,
            kind: kind,
            rssBytes: rss,
            cpuPercent: w.recentCPUPercent,
            source: label.source,
            startedAt: w.meta.startedAt,
            descendants: w.descendants.count,
            subtreeBytes: w.subtreeRSS
        )
    }

    func recordDiskCleanup(freed: UInt64) {
        today.reclaimedDiskBytes += freed
        save()
    }

    func recordKill(reclaimed: UInt64) {
        today.killedProcesses += 1
        today.reclaimedBytes += reclaimed
        save()
    }

    /// The last `days` days, newest first.
    func recent(days: Int = 7) -> [DailyFootprint] {
        var all = history
        all[today.day] = today
        return all.values.sorted { $0.day > $1.day }.prefix(days).map { $0 }
    }

    var weekCPUHours: Double { recent(days: 7).reduce(0) { $0 + $1.cpuHours } }
    var weekReclaimed: UInt64 { recent(days: 7).reduce(0) { $0 + $1.reclaimedBytes } }

    private func rolloverIfNeeded() {
        let key = Self.dayKey()
        guard key != today.day else { return }
        history[today.day] = today
        today = DailyFootprint(day: key)
        save()
    }

    func save() {
        var all = history
        all[today.day] = today
        // keep 90 days so the file does not grow without bound
        let keep = all.keys.sorted().suffix(90)
        all = all.filter { keep.contains($0.key) }
        history = all.filter { $0.key != today.day }
        try? JSONEncoder().encode(all).write(to: url, options: .atomic)
    }
}
