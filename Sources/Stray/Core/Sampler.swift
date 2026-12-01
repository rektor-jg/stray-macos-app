import Foundation



/// The sampling loop. Maintains metadata, history and — most importantly —
/// the memory of process ancestors, before those processes get orphaned.
final class Sampler {
    /// 120 samples × 3 s = 10 minutes of history. Enough to detect a leak (D3),
    /// and with ~750 readable processes it costs a few MB.
    static let historyDepth = 120
    static let interval: TimeInterval = 3.0

    private var metas: [Int32: ProcMeta] = [:]
    private var history: [Int32: RingBuffer<ProcMetrics>] = [:]
    /// Socket state history — only for candidates, because reading file descriptors
    /// is much more expensive than a regular sample and there is no point doing it for 765 processes.
    private var sockets: [Int32: RingBuffer<SocketSample>] = [:]
    private let ownUID = getuid()

    /// Own cost — a tool that catches resource hogs has to publicly show its own bill.
    ///
    /// A median, not the last reading. Individual ticks jump around (the first costs ~29 ms,
    /// because it reads the command line and environment of all 780 processes; every new process
    /// adds one `sysctl`), so reporting the last sample gave readings
    /// from 3.9 to 13.2 ms for the same steady state.
    private(set) var lastScanMillis: Double = 0
    private var recentCosts = RingBuffer<Double>(capacity: 20)

    /// The actual CPU cost, measured the same way as for any other process:
    /// via `proc_pid_rusage` on ourselves.
    ///
    /// The previous version used a stopwatch to measure the scan's WALL-CLOCK time and reported it as
    /// CPU usage. Those are two different things: a tick takes 7–10 ms of wall-clock time, but uses
    /// only 1 ms of CPU — the rest is waiting on syscalls and preemption. The app
    /// overstated its own bill tenfold and set off a chase
    /// after a performance regression that did not exist.
    private var lastSelfCPU: UInt64 = 0
    private var lastSelfCPUAt: Date?
    private var selfCPUSamples = RingBuffer<Double>(capacity: 20)

    /// Share of a single core, in percent — a number that is safe to show to the user.
    var selfCPUPercent: Double {
        let values = selfCPUSamples.values.sorted()
        guard !values.isEmpty else { return 0 }
        return values[values.count / 2]
    }
    /// The cost of the first tick — a one-off, so it is kept separately and never
    /// included in the median. Thrown into the shared pool, it inflated the median twofold.
    private(set) var coldStartMillis: Double = 0

    /// Median cost of the most recent ticks — a number that is safe to show to the user.
    var medianScanMillis: Double {
        let sorted = recentCosts.values.sorted()
        guard !sorted.isEmpty else { return 0 }
        return sorted[sorted.count / 2]
    }
    private(set) var trackedCount: Int = 0

    /// One sample of the whole system. Returns windows ready for the detectors.
    @discardableResult
    func tick(now: Date = Date()) -> [ProcWindow] {
        let started = Date()
        // The measurement covers the ENTIRE tick, including building the windows.
        //
        // It used to end right after the sampling loop and skipped the two most expensive
        // phases — socket probing and window building. The app reported a "2.6 ms tick"
        // for a tick that cost 247 ms. A number a program reports about itself
        // has to cover all the work it does.
        defer {
            lastScanMillis = Date().timeIntervalSince(started) * 1000
            if coldStartMillis == 0 {
                // The first tick reads the command line and environment of EVERY process.
                // Later ones do that only for new processes, so mixing them in is a measurement error.
                coldStartMillis = lastScanMillis
            } else {
                recentCosts.append(lastScanMillis)
            }
        }
        let pids = ProcScanner.listPIDs()
        var alive = Set<Int32>()

        for pid in pids {
            guard let (metrics, uid, name, ppid, startedAt) = ProcScanner.sample(pid, at: now)
            else { continue }
            // Own UID only — we could not kill root's processes anyway.
            guard uid == ownUID else { continue }
            alive.insert(pid)

            if metas[pid] == nil {
                // First sighting: NOW is the only moment when the parent is still alive
                // and the ancestry chain can be recorded.
                let ancestry = buildAncestry(startingFrom: ppid)
                // One sysctl yields both the arguments and the environment markers.
                let info = ProcScanner.processInfo(pid)
                let cmd = info.command ?? name
                metas[pid] = ProcMeta(
                    pid: pid,
                    uid: uid,
                    name: name,
                    command: cmd,
                    startedAt: startedAt,
                    firstSeenAt: now,
                    originalPPID: ppid,
                    originalAncestry: ancestry,
                    agentEnv: info.agent,
                    tty: ProcScanner.controllingTTY(pid)
                )
                history[pid] = RingBuffer(capacity: Self.historyDepth)
            }
            history[pid]?.append(metrics)
        }

        // clean up after processes that have disappeared
        for pid in metas.keys where !alive.contains(pid) {
            metas.removeValue(forKey: pid)
            history.removeValue(forKey: pid)
        }

        measureSelf(at: Date())
        trackedCount = metas.count

        // Sockets: orphaned developer tools only. On the source machine
        // that is two processes out of 765, so the cost is negligible and the payoff large —
        // ONE reading at the moment of the click cannot tell a server that is in use
        // from one holding a forgotten websocket.
        // The children map is built ONCE. The previous version called childMap() inside the loop,
        // i.e. rebuilt it separately for every candidate — the own cost jumped
        // from 4.0 to 7.1 ms per sample.
        // The children and RSS maps — ONE pass over the history per tick.
        //
        // There used to be two: `childMap()` for socket probing and a second, nearly identical one
        // for subtree metrics. On top of that, `childMap` read the last sample via
        // `ring.values.last`, i.e. it copied the ENTIRE 120-element buffer and allocated an
        // array just to take one element from it — for each of ~500 processes,
        // on every tick. The same bug had already been fixed once elsewhere; here it
        // survived because the second call looked like an innocent helper.
        var children: [Int32: [Int32]] = [:]
        var rssByPID: [Int32: UInt64] = [:]
        for (pid, ring) in history {
            guard let last = ring.last else { continue }
            children[last.ppid, default: []].append(pid)
            rssByPID[pid] = last.rss
        }

        let kids = children
        for (pid, meta) in metas {
            let isOrphanDevTool = history[pid]?.last?.ppid == 1 && meta.isOrphanableDevTool
            guard isOrphanDevTool else { sockets.removeValue(forKey: pid); continue }
            var sub = ProcScanner.socketState(pid)
            for child in descendants(of: pid, children: kids) {
                let s = ProcScanner.socketState(child)
                sub.listeningPorts.append(contentsOf: s.listeningPorts)
                sub.established += s.established
            }
            if sockets[pid] == nil { sockets[pid] = RingBuffer(capacity: Self.historyDepth) }
            sockets[pid]?.append(SocketSample(at: now,
                                              ports: Array(Set(sub.listeningPorts)).sorted(),
                                              established: sub.established))
        }

        return metas.compactMap { pid, meta in
            guard let ring = history[pid], ring.count > 0 else { return nil }
            // We build the full window ONLY for candidates.
            //
            // It used to be built for all 789 processes on every tick: a copy of up to 120 samples
            // plus a subtree walk, i.e. ~95 thousand struct copies per tick —
            // overwhelmingly for idle system daemons
            // that have no chance of triggering any detector.
            guard isCandidate(meta: meta, ring: ring) else { return nil }
            let samples = ring.values
            let kids = descendants(of: pid, children: children)
            let subtreeRSS = ([pid] + kids).reduce(UInt64(0)) { $0 + (rssByPID[$1] ?? 0) }
            return ProcWindow(meta: meta, samples: samples,
                              descendants: kids, subtreeRSS: subtreeRSS,
                              socketHistory: sockets[pid]?.values ?? [])
        }
    }

    /// A cheap pre-filter, computed from the LAST TWO samples — without copying the history.
    ///
    /// It must let through everything that might interest any detector or the ledger.
    /// The criteria are deliberately generous: an error in that direction costs a few microseconds,
    /// an error in the other direction means a missed finding.
    private func isCandidate(meta: ProcMeta, ring: RingBuffer<ProcMetrics>) -> Bool {
        // everything that belongs to AI — needed by the footprint ledger
        if meta.agentEnv != nil { return true }
        if AgentSignatures.isAgent(name: meta.name, command: meta.command) { return true }
        if meta.agentSession != nil { return true }

        let samples = ring.lastTwo
        guard let latest = samples.1 else { return false }

        // an orphan that is a developer tool — D2
        if latest.ppid == 1 && meta.isOrphanableDevTool { return true }

        // anything large in memory — D3 catches leaks measured in hundreds of MB
        if latest.rss > 100 * 1_048_576 { return true }

        // anything that actually burns CPU — D1
        if let previous = samples.0 {
            let elapsed = latest.at.timeIntervalSince(previous.at)
            if elapsed > 0, latest.cpuNanos >= previous.cpuNanos {
                let percent = Double(latest.cpuNanos - previous.cpuNanos) / (elapsed * 1e9) * 100
                if percent > 15 { return true }
            }
        }
        return false
    }

    /// The same measurement we use for other people's processes — applied to ourselves.
    private func measureSelf(at now: Date) {
        guard let (metrics, _, _, _, _) = ProcScanner.sample(getpid(), at: now) else { return }
        defer { lastSelfCPU = metrics.cpuNanos; lastSelfCPUAt = now }
        guard let before = lastSelfCPUAt, lastSelfCPU > 0 else { return }
        let elapsed = now.timeIntervalSince(before)
        guard elapsed > 0, metrics.cpuNanos >= lastSelfCPU else { return }
        let cpuSeconds = Double(metrics.cpuNanos - lastSelfCPU) / 1_000_000_000
        selfCPUSamples.append(cpuSeconds / elapsed * 100)
    }

    /// All descendants, breadth-first. The depth limit guards against a cycle
    /// in case of an inconsistent sample (a process vanished mid-scan).
    private func descendants(of pid: Int32, children: [Int32: [Int32]],
                             maxDepth: Int = 12) -> [Int32] {
        var result: [Int32] = []
        var frontier = children[pid] ?? []
        var depth = 0
        while !frontier.isEmpty && depth < maxDepth {
            result.append(contentsOf: frontier)
            frontier = frontier.flatMap { children[$0] ?? [] }
            depth += 1
        }
        return result
    }

    /// Walks up the PPID tree and collects the ancestors' names.
    /// Called only once per process, because that is the only time it makes sense — afterwards the parent may be gone.
    private func buildAncestry(startingFrom ppid: Int32, maxDepth: Int = 8) -> [String] {
        var chain: [String] = []
        var current = ppid
        var depth = 0
        while current > 1 && depth < maxDepth {
            if let cached = metas[current] {
                chain.append(cached.name)
                current = cached.originalPPID
            } else if let (_, _, name, parentPPID, _) = ProcScanner.sample(current, at: Date()) {
                chain.append(name)
                current = parentPPID
            } else {
                break
            }
            depth += 1
        }
        return chain
    }
}
