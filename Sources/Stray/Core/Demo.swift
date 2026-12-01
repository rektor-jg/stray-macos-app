import Foundation

/// Demo mode (`Stray --demo`): a fixed, made-up state for screenshots and recordings.
///
/// The real screen shows command lines, project paths and ports from the machine
/// it runs on — exactly what you don't want to put in the README or in
/// a recording. The demo tells the same story as the README (a loop in a regex, two
/// orphans left by a session, a leak), but with data that says nothing about anyone.
///
/// In this mode the engine does NOT sample, does NOT scan the disk and does NOT send any signals:
/// the PIDs below are invented and on a real machine could belong to anything.
struct DemoState {
    let findings: [Finding]
    let tracked: [TrackedProcess]
    let live: LiveFootprint
    let today: DailyFootprint
    let weekCPUHours: Double
    let disk: DiskReport
    let trackedCount: Int
    let selfCostPercent: Double

    static func make(now: Date = Date()) -> DemoState {
        let mb: UInt64 = 1 << 20
        let gb: UInt64 = 1 << 30

        let live = SessionSource(vendor: "claude", sessionID: "demo-52cefadb", pid: 2061,
                                 alive: true, tty: "ttys000")
        let gone = SessionSource(vendor: "codex", sessionID: "demo-a91f03c2", pid: 3388,
                                 alive: false, tty: "ttys002")
        let second = SessionSource(vendor: "claude", sessionID: "demo-7d10be44", pid: 2934,
                                   alive: true, tty: "ttys004")

        let findings = [
            Finding(
                detector: .spinner, severity: .critical, pid: 48211,
                title: "python3 parse_logs.py",
                summary: L("spinner.summary", "6 h 51 min", 95.0),
                detail: [
                    L("spinner.cpu", 95.0, "10 min"),
                    L("spinner.thread"),
                    L("spinner.idle", UInt64(0)),
                    L("spinner.age", "6 h 51 min"),
                    L("spinner.csw", 12),
                ],
                attribution: L("attribution.env.live", live.label, 2061),
                reclaimBytes: 38 * mb, command: "python3 parse_logs.py --since 30d",
                startedAt: now.addingTimeInterval(-(6 * 3600 + 51 * 60)),
                descendants: 0, subtreeBytes: 38 * mb, interruptsWork: false, source: live),
            Finding(
                detector: .orphan, severity: .warning, pid: 12672,
                title: "next dev :3111",
                summary: L("orphan.summary", "4 h 37 min", 654.0),
                detail: [
                    L("orphan.parent.env"),
                    L("orphan.age", "4 h 37 min", 3, 654.0),
                    L("orphan.notty"),
                    L("orphan.ports", "3111", 0),
                ],
                attribution: L("attribution.env.dead", gone.label, 3388),
                reclaimBytes: 654 * mb, command: "npm exec next dev -p 3111",
                startedAt: now.addingTimeInterval(-(4 * 3600 + 37 * 60)),
                descendants: 2, subtreeBytes: 654 * mb, interruptsWork: false, source: gone),
            Finding(
                detector: .leak, severity: .warning, pid: 51007,
                title: "vite :5173",
                summary: L("leak.summary", 212.0, "10 min"),
                detail: [L("leak.now", 690.0, 212.0), L("leak.monotonic", 100.0)],
                attribution: L("attribution.env.dead", gone.label, 3388),
                reclaimBytes: 0, command: "node node_modules/.bin/vite --port 5173",
                startedAt: now.addingTimeInterval(-(2 * 3600 + 5 * 60)),
                descendants: 1, subtreeBytes: 712 * mb, interruptsWork: false, source: gone),
            Finding(
                detector: .orphan, severity: .info, pid: 39845,
                title: "expo start :8081",
                summary: L("orphan.summary.inuse", 5, 443.0),
                detail: [
                    L("orphan.parent.env"),
                    L("orphan.age", "59 min", 4, 443.0),
                    L("orphan.notty"),
                    L("orphan.ports", "8081", 5),
                ],
                attribution: L("attribution.env.live", live.label, 2061),
                reclaimBytes: 0, command: "npm exec expo start --port 8081",
                startedAt: now.addingTimeInterval(-59 * 60),
                descendants: 3, subtreeBytes: 443 * mb, interruptsWork: true, source: live),
        ]

        func proc(_ pid: Int32, _ title: String, _ kind: TrackedProcess.Kind, _ rss: UInt64,
                  _ cpu: Double, _ source: SessionSource?, minutes: Double) -> TrackedProcess {
            TrackedProcess(pid: pid, title: title, kind: kind, rssBytes: rss, cpuPercent: cpu,
                           source: source, startedAt: now.addingTimeInterval(-minutes * 60),
                           descendants: 0, subtreeBytes: rss)
        }
        let tracked = [
            proc(2061, "claude", .cliSession, 412 * mb, 3.1, live, minutes: 412),
            proc(2934, "claude", .cliSession, 298 * mb, 1.4, second, minutes: 96),
            proc(1187, "Claude", .desktopApp, 690 * mb, 2.2, nil, minutes: 1440),
            proc(1203, "Claude Helper (Renderer)", .helper, 241 * mb, 0.8, nil, minutes: 1440),
            proc(5120, "tsc --watch", .descendant, 210 * mb, 0.3, second, minutes: 90),
            proc(5133, "node mcp-server.js", .descendant, 96 * mb, 0.1, second, minutes: 90),
            proc(7741, "node server.js :4000", .unattributed, 118 * mb, 0.0, nil, minutes: 2210),
            proc(7790, "node worker.js", .unattributed, 118 * mb, 0.0, nil, minutes: 2200),
        ]

        var footprint = LiveFootprint()
        footprint.agentProcesses = 13
        footprint.cliSessions = 3
        footprint.desktopProcesses = 8
        footprint.helperProcesses = 2
        footprint.descendantProcesses = 9
        footprint.unattributed = 2
        footprint.cpuPercent = 104
        footprint.rssBytes = UInt64(3.8 * Double(gb))
        footprint.unattributedRSSBytes = 236 * mb

        var day = DailyFootprint(day: FootprintLedger.dayKey())
        day.cpuSeconds = 2.4 * 3600
        day.peakRSSBytes = UInt64(4.6 * Double(gb))
        day.maxProcesses = 27
        day.killedProcesses = 3
        day.reclaimedBytes = UInt64(1.9 * Double(gb))
        day.reclaimedDiskBytes = UInt64(6.2 * Double(gb))
        day.observedSeconds = now.timeIntervalSince(Calendar.current.startOfDay(for: now))

        func item(_ path: String, _ name: String, _ bytes: UInt64, _ cat: DiskCategory,
                  _ conf: Confidence, safe: Bool, note: String, cmd: String? = nil) -> DiskItem {
            DiskItem(path: path, displayName: name, bytes: bytes, category: cat,
                     confidenceRaw: conf.rawValue, safeToDelete: safe, note: note,
                     suggestedCommand: cmd, deletableBytes: safe ? bytes : 0)
        }
        var disk = DiskReport()
        disk.items = [
            item("/demo/.claude/projects", "~/.claude/projects", UInt64(2.3 * Double(gb)),
                 .agentData, .measured, safe: false, note: L("disk.note.transcripts")),
            item("/demo/.codex/sessions", "~/.codex/sessions", UInt64(1.4 * Double(gb)),
                 .agentData, .measured, safe: false, note: L("disk.note.codex")),
            item("/demo/scratch/landing-v1", "landing", 860 * mb, .deadArtifact, .traced,
                 safe: true, note: L("disk.note.deadagent", "~/dev/landing-v1")),
            item("/demo/Library/Developer/Xcode/DerivedData", "Xcode DerivedData",
                 UInt64(18.4 * Double(gb)), .buildCache, .inferred, safe: true,
                 note: L("disk.note.cache")),
            item("/demo/.npm/_cacache", "npm cache", UInt64(3.9 * Double(gb)), .packageCache,
                 .inferred, safe: true, note: L("disk.note.cache"), cmd: "npm cache clean --force"),
            item("/demo/dev/landing-v1/node_modules", "~/dev/landing-v1/node_modules",
                 UInt64(1.2 * Double(gb)), .nodeModules, .inferred, safe: false,
                 note: L("disk.note.nodemodules.agent")),
            item("/demo/dev/prototype/node_modules", "~/dev/prototype/node_modules",
                 640 * mb, .nodeModules, .inferred, safe: false, note: L("disk.note.nodemodules")),
        ]
        disk.scannedAt = now
        disk.durationSeconds = 8.4

        return DemoState(findings: findings, tracked: tracked, live: footprint, today: day,
                         weekCPUHours: 14.8, disk: disk, trackedCount: 486,
                         selfCostPercent: 0.71)
    }
}
