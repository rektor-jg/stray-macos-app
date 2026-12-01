import Foundation

/// Process metadata — collected once, when the process is first seen.
/// `command` comes from KERN_PROCARGS2, which is significantly more expensive than proc_pidinfo,
/// so it must not be read on every sample.
struct ProcMeta: Sendable, Identifiable {
    let pid: Int32
    let uid: uid_t
    let name: String
    let command: String
    let startedAt: Date
    let firstSeenAt: Date

    /// The PPID from the moment the process was seen for the FIRST time.
    ///
    /// This is the crux of attribution: once the parent dies, launchd rewrites `ppid` to 1
    /// and the information about who launched this process is lost for good.
    /// Since we sample continuously, we saw this process while its parent was still alive.
    let originalPPID: Int32
    /// The chain of ancestors (names) from the moment of first sighting, from the parent upwards.
    let originalAncestry: [String]

    /// A trace read from the process's environment. It takes precedence over the ancestry chain,
    /// because it is a measurement, not an inference — and it survives orphaning.
    let agentEnv: ProcScanner.AgentEnv?

    /// The controlling terminal from the moment of first sighting; `nil` = none (`??` in `ps`).
    let tty: String?

    /// Whether this is a command-line developer tool whose orphaning is suspicious
    /// — computed ONCE, when the process is first seen.
    ///
    /// `command` does not change for the whole life of the process, so neither does the answer.
    /// Computing it on every tick meant splitting the same command lines
    /// into the same words 500 times per tick, in four different places in the program.
    let isOrphanableDevTool: Bool

    /// The field is computed HERE rather than passed in from outside — otherwise it would be possible to
    /// build a `ProcMeta` whose classification contradicts its own command line.
    init(pid: Int32, uid: uid_t, name: String, command: String,
         startedAt: Date, firstSeenAt: Date, originalPPID: Int32,
         originalAncestry: [String], agentEnv: ProcScanner.AgentEnv?, tty: String?) {
        self.pid = pid
        self.uid = uid
        self.name = name
        self.command = command
        self.startedAt = startedAt
        self.firstSeenAt = firstSeenAt
        self.originalPPID = originalPPID
        self.originalAncestry = originalAncestry
        self.agentEnv = agentEnv
        self.tty = tty
        self.isOrphanableDevTool = ProcessRules.isDevTool(command)
            && !ProcessRules.isGUIApp(command)
    }

    var id: Int32 { pid }

    /// Which agent session this process belongs to.
    ///
    /// The order matters here: the environment beats the ancestry chain, because it is a fact
    /// read from the process, not an inference from a tree that may have fallen apart.
    var agentSession: String? {
        if let env = agentEnv { return env.vendor }
        return originalAncestry.first { AgentSignatures.isAgent($0) }
    }

    /// How we know about the session membership — it directly affects
    /// what we are allowed to tell the user.
    var agentConfidence: Confidence? {
        if agentEnv != nil { return .measured }
        return agentSession != nil ? .traced : nil
    }

    /// A readable session description: the identifier if there is one, otherwise the PID.
    var sessionLabel: String? {
        guard let env = agentEnv else { return agentSession }
        if let id = env.sessionID { return "\(env.vendor) \(id.prefix(8))" }
        if let pid = env.agentPID { return "\(env.vendor) (PID \(pid))" }
        return env.vendor
    }
}

/// Socket state at a single point in time.
struct SocketSample: Sendable {
    let at: Date
    let ports: [Int]
    let established: Int
}

/// A time series — numbers only, no Strings. Kept in a ring buffer,
/// so every byte per sample is multiplied by ~750 processes × 120 samples.
struct ProcMetrics: Sendable {
    let at: Date
    let ppid: Int32
    let threads: Int32
    let cpuNanos: UInt64        // user + system, cumulative
    let rss: UInt64
    let diskRead: UInt64        // cumulative
    let diskWritten: UInt64     // cumulative
    let wakeups: UInt64         // interrupt + idle, cumulative
    let contextSwitches: Int32  // cumulative
}

/// An observation window for a single process — the input for the detectors.
struct ProcWindow: Sendable {
    let meta: ProcMeta
    let samples: [ProcMetrics]   // ascending by time

    /// The process's descendants along with their RSS.
    ///
    /// Necessary, because `npm exec next dev` is really a chain npm → node → next-server,
    /// in which the process visible at the top holds 56 MB and its grandchild 531 MB.
    /// Measuring only the root understates the reclaimable memory tenfold and — worse —
    /// killing only the root would orphan the children even further.
    let descendants: [Int32]
    let subtreeRSS: UInt64

    /// Socket history. Empty for processes that are not candidates.
    let socketHistory: [SocketSample]

    var latest: ProcMetrics? { samples.last }
    var oldest: ProcMetrics? { samples.first }

    var span: TimeInterval {
        guard let a = oldest, let b = latest else { return 0 }
        return b.at.timeIntervalSince(a.at)
    }

    var age: TimeInterval {
        (latest?.at ?? Date()).timeIntervalSince(meta.startedAt)
    }

    /// Average CPU usage over the window, as a percentage of one core.
    var cpuPercent: Double {
        guard let a = oldest, let b = latest, span > 0 else { return 0 }
        let dCPU = Double(b.cpuNanos &- a.cpuNanos)
        return dCPU / (span * 1_000_000_000) * 100
    }

    /// CPU usage from the LAST TWO samples — "now", not the window average.
    ///
    /// `cpuPercent` averages over the whole window, and the window spans up to 6 minutes (120 samples × 3 s),
    /// because the detectors ask "has this been burning CPU FOR A WHILE". The tracked list asks
    /// the opposite: "what is eating CPU RIGHT NOW". A process that held 100% for
    /// 10 seconds shows 3% in a six-minute average — so the column shows zero
    /// exactly when something interesting is happening.
    var recentCPUPercent: Double {
        guard samples.count >= 2 else { return cpuPercent }
        let a = samples[samples.count - 2]
        let b = samples[samples.count - 1]
        let elapsed = b.at.timeIntervalSince(a.at)
        guard elapsed > 0, b.cpuNanos >= a.cpuNanos else { return 0 }
        return Double(b.cpuNanos - a.cpuNanos) / (elapsed * 1_000_000_000) * 100
    }

    var deltaDiskBytes: UInt64 {
        guard let a = oldest, let b = latest else { return 0 }
        return (b.diskRead &- a.diskRead) &+ (b.diskWritten &- a.diskWritten)
    }

    var deltaWakeups: UInt64 {
        guard let a = oldest, let b = latest else { return 0 }
        return b.wakeups &- a.wakeups
    }

    var deltaContextSwitches: Int32 {
        guard let a = oldest, let b = latest else { return 0 }
        return b.contextSwitches &- a.contextSwitches
    }

    /// Whether the process had exactly one thread throughout the whole observation.
    var singleThreadedThroughout: Bool {
        !samples.isEmpty && samples.allSatisfy { $0.threads == 1 }
    }

    var isOrphan: Bool { latest?.ppid == 1 }

    var listeningPorts: [Int] { socketHistory.last?.ports ?? [] }

    /// How many connections there were at the peak of the observation.
    ///
    /// A single reading at the moment of the click cannot tell a server someone is
    /// using from one holding a forgotten websocket. The maximum over the whole
    /// window can: over ten minutes of real work, connections do appear.
    var peakEstablished: Int { socketHistory.map(\.established).max() ?? 0 }

    /// Whether there was not a single connection during the ENTIRE window.
    var neverConnected: Bool { !socketHistory.isEmpty && peakEstablished == 0 }

    /// How long the observation of this process's sockets has been going on.
    var socketWindowSpan: TimeInterval {
        guard let a = socketHistory.first, let b = socketHistory.last else { return 0 }
        return b.at.timeIntervalSince(a.at)
    }

    var rssMB: Double { Double(latest?.rss ?? 0) / 1_048_576 }

    /// Memory of the whole subtree — that is how much will actually be returned after cleanup.
    var subtreeRSSMB: Double { Double(subtreeRSS) / 1_048_576 }

    /// Whether the process was already an orphan at the moment it was first seen.
    /// In that case the ancestry chain cannot be reconstructed — and that has to be said plainly,
    /// instead of claiming that "the parent PID 1 is dead".
    var orphanedBeforeWeStarted: Bool { meta.originalPPID <= 1 }

    /// RSS growth over the window, in MB (can be negative).
    var rssGrowthMB: Double {
        guard let a = oldest, let b = latest else { return 0 }
        return (Double(b.rss) - Double(a.rss)) / 1_048_576
    }

    /// The fraction of consecutive samples where RSS did not decrease — a leak signal.
    var monotonicRSSRatio: Double {
        guard samples.count > 1 else { return 0 }
        var rising = 0
        for i in 1..<samples.count where samples[i].rss >= samples[i-1].rss { rising += 1 }
        return Double(rising) / Double(samples.count - 1)
    }
}


