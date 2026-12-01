import Foundation

protocol Detector {
    var id: DetectorID { get }
    func evaluate(_ window: ProcWindow, config: DetectorConfig) -> Finding?
}

typealias SocketProbe = @Sendable (Int32) -> (listeningPorts: [Int], established: Int)

struct DetectorConfig: Sendable {
    /// Injected, because otherwise the detector is not a pure function and a test hits
    /// a real process running on the machine with a made-up PID.
    /// (That is exactly what happened on the first test run.)
    var socketProbe: SocketProbe = { ProcScanner.socketState($0) }

    // D1 — Spinner
    var spinnerCPUPercent: Double = 70
    var spinnerMinSpan: TimeInterval = 90
    var spinnerMaxWakeups: UInt64 = 20

    // D2 — Orphan
    var orphanMinAge: TimeInterval = 30 * 60
    /// How long sockets must be observed before a lack of connections counts as evidence.
    var socketWindowRequired: TimeInterval = 5 * 60

    // D3 — Leak
    var leakMinGrowthMB: Double = 200
    var leakMonotonicRatio: Double = 0.8
    var leakMinSpan: TimeInterval = 300

    /// Grace period — a freshly started process is always innocent.
    var graceperiod: TimeInterval = 60

    static let `default` = DetectorConfig()
}

// MARK: - D1 Spinner

/// High CPU + a single thread + zero wakeups + zero I/O = a loop making no progress.
///
/// The CPU threshold alone is useless: an Xcode build also holds 100% and that is correct.
/// What decides it is the ABSENCE OF PROGRESS. A compiler and a bundler constantly write
/// to disk and have dozens of wakeups per second; a process buried in regex backtracking
/// does nothing but burn cycles.
struct SpinnerDetector: Detector {
    let id = DetectorID.spinner

    func evaluate(_ w: ProcWindow, config c: DetectorConfig) -> Finding? {
        guard w.age > c.graceperiod,
              w.span >= c.spinnerMinSpan,
              w.cpuPercent > c.spinnerCPUPercent,
              w.singleThreadedThroughout,
              w.deltaWakeups <= c.spinnerMaxWakeups,
              w.deltaDiskBytes == 0
        else { return nil }

        // Builds get a long leash — they may burn 100% CPU for hours.
        // In practice they would fail the I/O test anyway, but the exception is explicit,
        // not implied.
        guard !ProcessRules.isLongRunningBuild(w.meta.command) else { return nil }

        var detail = [
            L("spinner.cpu", w.cpuPercent, fmt(w.span)),
            L("spinner.thread"),
            L("spinner.idle", w.deltaWakeups),
            L("spinner.age", fmt(w.age)),
        ]
        if w.deltaContextSwitches < 50 {
            detail.append(L("spinner.csw", w.deltaContextSwitches))
        }

        return Finding(
            detector: id,
            severity: .critical,
            pid: w.meta.pid,
            title: Titles.short(for: w.meta),
            summary: L("spinner.summary", fmt(w.age), w.cpuPercent),
            detail: detail,
            attribution: Titles.attribution(for: w.meta),
            reclaimBytes: w.subtreeRSS,
            command: w.meta.command,
            startedAt: w.meta.startedAt,
            descendants: w.descendants.count,
            subtreeBytes: w.subtreeRSS,
            interruptsWork: false,          // a loop with no progress serves no one
            source: Titles.source(for: w.meta)
        )
    }
}

// MARK: - D2 Orphan

/// PPID == 1 means the shell that started this process died long ago
/// and launchd adopted it.
///
/// NOTE: PPID == 1 on its own is a worthless signal — EVERY GUI app has PPID 1,
/// because launchd starts it. What decides it is that the process is a command-line
/// developer tool and not an application.
struct OrphanDetector: Detector {
    let id = DetectorID.orphan

    func evaluate(_ w: ProcWindow, config c: DetectorConfig) -> Finding? {
        guard w.isOrphan,
              w.age > c.orphanMinAge,
              w.meta.isOrphanableDevTool
        else { return nil }

        // We take the socket state from the HISTORY, not from a single reading.
        // The sampler collects it for the whole subtree, because the port is held by
        // a grandchild, not the root.
        let ports: [Int]
        let established: Int
        let observedLongEnough: Bool
        if !w.socketHistory.isEmpty {
            ports = w.listeningPorts
            established = w.peakEstablished
            observedLongEnough = w.socketWindowSpan >= c.socketWindowRequired
        } else {
            // Fallback for the first tick, before any history has accumulated.
            var p: [Int] = []
            var e = 0
            for pid in [w.meta.pid] + w.descendants {
                let s = c.socketProbe(pid)
                p.append(contentsOf: s.listeningPorts)
                e += s.established
            }
            ports = Array(Set(p)).sorted()
            established = e
            observedLongEnough = false
        }
        let sockets = (listeningPorts: ports, established: established)
        let inUse = sockets.established > 0

        var detail = [
            // Order matters: if the environment gives the session away, we must not write
            // "origin cannot be determined" — the line below gives its identifier.
            w.meta.agentEnv != nil
                ? L("orphan.parent.env")
                : (w.orphanedBeforeWeStarted
                    ? L("orphan.parent.unknown")
                    : L("orphan.parent.dead", w.meta.originalPPID)),
            L("orphan.age", fmt(w.age), w.descendants.count + 1, w.subtreeRSSMB),
        ]
        // A second, independent piece of evidence. PPID == 1 says the parent died; the lack of
        // a controlling terminal says why nobody cleaned this up afterwards: without a PTY
        // there is no SIGHUP.
        if w.meta.tty == nil {
            detail.append(L("orphan.notty"))
        }
        if !sockets.listeningPorts.isEmpty {
            let portList = sockets.listeningPorts.map(String.init).joined(separator: ", ")
            detail.append(observedLongEnough
                ? L("orphan.ports.window", portList, sockets.established,
                    Int(w.socketWindowSpan / 60))
                : L("orphan.ports", portList, sockets.established))
        }

        // "In use" beats "orphan". Metro with a simulator attached is alive —
        // we show it but do not alarm. That is what sets a tool apart from a noisy alarm clock.
        return Finding(
            detector: id,
            severity: inUse ? .info : .warning,
            pid: w.meta.pid,
            title: Titles.short(for: w.meta),
            summary: inUse
                ? L("orphan.summary.inuse", sockets.established, w.subtreeRSSMB)
                : L("orphan.summary", fmt(w.age), w.subtreeRSSMB),
            detail: detail,
            attribution: Titles.attribution(for: w.meta),
            reclaimBytes: inUse ? 0 : w.subtreeRSS,
            command: w.meta.command,
            startedAt: w.meta.startedAt,
            descendants: w.descendants.count,
            subtreeBytes: w.subtreeRSS,
            interruptsWork: inUse,          // this is the ONLY place where that is sometimes true
            source: Titles.source(for: w.meta)
        )
    }
}

// MARK: - D3 Leak

struct LeakDetector: Detector {
    let id = DetectorID.leak

    func evaluate(_ w: ProcWindow, config c: DetectorConfig) -> Finding? {
        guard w.span >= c.leakMinSpan,
              w.rssGrowthMB >= c.leakMinGrowthMB,
              w.monotonicRSSRatio >= c.leakMonotonicRatio
        else { return nil }

        return Finding(
            detector: id,
            severity: .warning,
            pid: w.meta.pid,
            title: Titles.short(for: w.meta),
            summary: L("leak.summary", w.rssGrowthMB, fmt(w.span)),
            detail: [
                L("leak.now", w.rssMB, w.rssGrowthMB),
                L("leak.monotonic", w.monotonicRSSRatio * 100),
            ],
            attribution: Titles.attribution(for: w.meta),
            reclaimBytes: 0,
            command: w.meta.command,
            startedAt: w.meta.startedAt,
            descendants: w.descendants.count,
            subtreeBytes: w.subtreeRSS,
            interruptsWork: false,
            source: Titles.source(for: w.meta)
        )
    }
}

// MARK: - helpers

private func fmt(_ t: TimeInterval) -> String {
    let s = Int(t)
    if s < 60 { return "\(s) s" }
    if s < 3600 { return "\(s / 60) min" }
    return "\(s / 3600) h \((s % 3600) / 60) min"
}


