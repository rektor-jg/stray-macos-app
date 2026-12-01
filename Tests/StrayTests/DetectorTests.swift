import XCTest
@testable import Stray

/// Detectors are pure functions (window) -> Finding?, so they can be tested without the system.
/// The fixtures reproduce the incident of 18.08.2026 that gave rise to the project.
final class DetectorTests: XCTestCase {

    /// A configuration cut off from the system — no test may depend on
    /// what happens to be running on the machine.
    private func offline(sockets: [Int32: (listeningPorts: [Int], established: Int)] = [:])
        -> DetectorConfig {
        var c = DetectorConfig.default
        c.socketProbe = { pid in sockets[pid] ?? (listeningPorts: [], established: 0) }
        return c
    }

    // MARK: - building windows

    private func window(
        name: String = "Python",
        command: String = "python3 -",
        ppid: Int32 = 1,
        ageSeconds: TimeInterval = 6 * 3600,
        spanSeconds: TimeInterval = 120,
        sampleCount: Int = 40,
        cpuPercent: Double,
        threads: Int32,
        diskGrowthPerSample: UInt64 = 0,
        wakeupsPerSample: UInt64 = 0,
        rssStartMB: Double = 50,
        rssEndMB: Double? = nil,
        descendants: [Int32] = [],
        subtreeExtraMB: Double = 0,
        agentEnv: ProcScanner.AgentEnv? = nil,
        socketHistory: [SocketSample] = []
    ) -> ProcWindow {
        let now = Date()
        let start = now.addingTimeInterval(-ageSeconds)
        let meta = ProcMeta(
            pid: 60858, uid: getuid(), name: name, command: command,
            startedAt: start, firstSeenAt: now.addingTimeInterval(-spanSeconds),
            originalPPID: ppid == 1 ? 60836 : ppid,
            originalAncestry: ["zsh", "claude.exe"],
            agentEnv: agentEnv,
            tty: nil
        )
        let step = spanSeconds / Double(max(1, sampleCount - 1))
        let cpuPerSampleNanos = UInt64(cpuPercent / 100 * step * 1_000_000_000)
        let rssEnd = rssEndMB ?? rssStartMB
        var samples: [ProcMetrics] = []
        for i in 0..<sampleCount {
            let f = Double(i) / Double(max(1, sampleCount - 1))
            samples.append(ProcMetrics(
                at: now.addingTimeInterval(-spanSeconds + step * Double(i)),
                ppid: ppid,
                threads: threads,
                cpuNanos: cpuPerSampleNanos * UInt64(i),
                rss: UInt64((rssStartMB + (rssEnd - rssStartMB) * f) * 1_048_576),
                diskRead: diskGrowthPerSample * UInt64(i),
                diskWritten: 0,
                wakeups: wakeupsPerSample * UInt64(i),
                contextSwitches: Int32(i)
            ))
        }
        return ProcWindow(meta: meta, samples: samples,
                          descendants: descendants,
                          subtreeRSS: UInt64((rssEnd + subtreeExtraMB) * 1_048_576),
                          socketHistory: socketHistory)
    }

    // MARK: - D1 Spinner

    func testSpinnerCatchesTheOriginalIncident() {
        // Python, 95% CPU, 1 thread, 0 wakeups, 0 I/O, 6 h 51 min of uptime.
        let w = window(cpuPercent: 95, threads: 1)
        let f = SpinnerDetector().evaluate(w, config: .default)
        XCTAssertNotNil(f, "the deadlock signature must be detected")
        XCTAssertEqual(f?.severity, .critical)
        XCTAssertEqual(f?.detector, .spinner)
        XCTAssertEqual(f?.attribution, L("attribution.agent", "claude.exe", Int32(60836)),
                       "attribution independent of the UI language")
    }

    func testSpinnerIgnoresBusyProcessThatDoesIO() {
        // Bundler/compiler: high CPU, but it writes to disk. This is NOT a failure.
        let w = window(cpuPercent: 98, threads: 1, diskGrowthPerSample: 4096)
        XCTAssertNil(SpinnerDetector().evaluate(w, config: .default),
                     "a process doing I/O is making progress — it must not be reported")
    }

    func testSpinnerIgnoresMultithreadedLoad() {
        let w = window(cpuPercent: 400, threads: 12)
        XCTAssertNil(SpinnerDetector().evaluate(w, config: .default))
    }

    func testSpinnerIgnoresProcessWithWakeups() {
        // A healthy process yields control — it has wakeups.
        let w = window(cpuPercent: 90, threads: 1, wakeupsPerSample: 50)
        XCTAssertNil(SpinnerDetector().evaluate(w, config: .default))
    }

    func testSpinnerRespectsGracePeriod() {
        let w = window(ageSeconds: 30, cpuPercent: 99, threads: 1)
        XCTAssertNil(SpinnerDetector().evaluate(w, config: .default),
                     "a freshly started process is always innocent")
    }

    func testSpinnerIgnoresKnownBuildTool() {
        let w = window(name: "xcodebuild", command: "xcodebuild -scheme App build",
                       cpuPercent: 99, threads: 1)
        XCTAssertNil(SpinnerDetector().evaluate(w, config: .default),
                     "builds are allowed to burn CPU for hours")
    }

    // MARK: - D2 Orphan

    func testOrphanCatchesForgottenDevServer() {
        let w = window(name: "node", command: "npm exec next dev -p 3111 -H 0.0.0.0",
                       ppid: 1, ageSeconds: 4 * 3600 + 37 * 60,
                       cpuPercent: 0, threads: 6, rssStartMB: 531)
        let f = OrphanDetector().evaluate(w, config: offline())
        XCTAssertNotNil(f)
        XCTAssertEqual(f?.title, "next dev :3111", "the title must be readable, not 200 characters of argv")
        XCTAssertEqual(f?.severity, .warning)
    }

    func testOrphanIgnoresGUIApps() {
        // EVERY GUI app has PPID 1 — without this filter we would report the entire Dock.
        let w = window(
            name: "Brave Browser",
            command: "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
            ppid: 1, ageSeconds: 9 * 3600, cpuPercent: 18, threads: 25)
        XCTAssertNil(OrphanDetector().evaluate(w, config: offline()),
                     "a GUI app with PPID 1 is normal, not an orphan")
    }

    func testOrphanIgnoresYoungProcess() {
        let w = window(name: "node", command: "npm exec vite",
                       ppid: 1, ageSeconds: 120, cpuPercent: 1, threads: 4)
        XCTAssertNil(OrphanDetector().evaluate(w, config: offline()))
    }

    func testOrphanIgnoresNonDevTool() {
        let w = window(name: "coreaudiod", command: "/usr/sbin/coreaudiod",
                       ppid: 1, ageSeconds: 40 * 3600, cpuPercent: 2, threads: 3)
        XCTAssertNil(OrphanDetector().evaluate(w, config: offline()))
    }

    /// Regression: the first scan of a live system showed 56 MB instead of 654 MB,
    /// because only the `npm` process was measured, not its grandchild `next-server`.
    func testOrphanReclaimCountsWholeSubtree() {
        let w = window(name: "node", command: "npm exec next dev -p 3111",
                       ppid: 1, ageSeconds: 5 * 3600,
                       cpuPercent: 0, threads: 6,
                       rssStartMB: 56, rssEndMB: 56,
                       descendants: [12689, 12690], subtreeExtraMB: 598)
        let f = OrphanDetector().evaluate(w, config: offline())
        XCTAssertNotNil(f)
        let reclaimMB = Double(f!.reclaimBytes) / 1_048_576
        XCTAssertEqual(reclaimMB, 654, accuracy: 1,
                       "the reclaim must cover the whole subtree, not just the root")
        XCTAssertTrue(f!.detail.contains { $0.contains("3") },
                      "the description must mention the number of processes in the subtree")
    }

    /// "In use" beats "orphan": Metro with an attached simulator is alive.
    func testOrphanWithLiveConnectionsIsNotAlarming() {
        let w = window(name: "node", command: "npm exec expo start --port 8081",
                       ppid: 1, ageSeconds: 2 * 3600,
                       cpuPercent: 0, threads: 8,
                       rssStartMB: 80, descendants: [39861], subtreeExtraMB: 828)
        let cfg = offline(sockets: [39861: (listeningPorts: [8081], established: 10)])
        let f = OrphanDetector().evaluate(w, config: cfg)
        XCTAssertEqual(f?.severity, .info, "must not raise an alarm about a server that someone is using")
        XCTAssertEqual(f?.reclaimBytes, 0, "there is nothing to reclaim here")
    }

    /// Socket history beats a one-off reading: a server that has not seen a single
    /// connection in ten minutes is dead regardless of
    /// what a single measurement shows.
    func testOrphanUsesSocketHistoryNotSingleReading() {
        let now = Date()
        // Zero connections for 10 minutes — even though the instantaneous probe "sees" one.
        let history = (0..<200).map {
            SocketSample(at: now.addingTimeInterval(-600 + Double($0) * 3),
                         ports: [3111], established: 0)
        }
        let w = window(name: "node", command: "npm exec next dev -p 3111",
                       ppid: 1, ageSeconds: 5 * 3600, cpuPercent: 0, threads: 6,
                       rssStartMB: 800, socketHistory: history)
        let cfg = offline(sockets: [60858: (listeningPorts: [3111], established: 1)])
        let f = OrphanDetector().evaluate(w, config: cfg)
        XCTAssertEqual(f?.severity, .warning, "no connections across the whole window = a superfluous server")
        // The windowed message includes the observation time; the fallback variant (single reading) does not.
        XCTAssertTrue(f!.detail.contains { $0.contains(" min") },
                      "the description must say how long we observed")
    }

    func testOrphanWithConnectionsInHistoryStaysInfo() {
        let now = Date()
        let history = (0..<200).map { i in
            SocketSample(at: now.addingTimeInterval(-600 + Double(i) * 3),
                         ports: [8081], established: i % 50 == 0 ? 5 : 0)
        }
        let w = window(name: "node", command: "npm exec expo start --port 8081",
                       ppid: 1, ageSeconds: 3 * 3600, cpuPercent: 0, threads: 8,
                       rssStartMB: 700, socketHistory: history)
        let f = OrphanDetector().evaluate(w, config: offline())
        XCTAssertEqual(f?.severity, .info, "connections in the window = someone is using it")
    }

    /// Regression: the message "parent (PID 1) is no longer alive" made no sense for processes
    /// that were orphaned before Stray started.
    func testAttributionAdmitsUnknownOrigin() {
        let meta = ProcMeta(pid: 12672, uid: 501, name: "node",
                            command: "npm exec next dev -p 3111",
                            startedAt: Date(), firstSeenAt: Date(),
                            originalPPID: 1, originalAncestry: [], agentEnv: nil, tty: nil)
        let attribution = Titles.attribution(for: meta)
        XCTAssertEqual(attribution, L("attribution.unknown"))
    }

    /// Orphans without a controlling terminal get an explanation of WHY nobody cleaned them up.
    func testOrphanExplainsMissingControllingTerminal() {
        let w = window(name: "node", command: "npm exec next dev -p 3111",
                       ppid: 1, ageSeconds: 5 * 3600, cpuPercent: 0, threads: 6, rssStartMB: 500)
        // the fixture has tty: nil by default — exactly the state of an orphan left by an agent
        let f = OrphanDetector().evaluate(w, config: offline())
        XCTAssertTrue(f!.detail.contains { $0.contains("SIGHUP") },
                      "the description must explain the mechanism: no PTY = no SIGHUP")
    }

    /// A finding carries its source session for grouping.
    func testFindingCarriesSourceSession() {
        let env = ProcScanner.AgentEnv(vendor: "claude", sessionID: "52cefadb-1234",
                                       agentPID: 2061, entrypoint: "cli")
        let w = window(name: "node", command: "npm exec next dev -p 3111",
                       ppid: 1, ageSeconds: 5 * 3600, cpuPercent: 0, threads: 6,
                       rssStartMB: 500, agentEnv: env)
        let f = OrphanDetector().evaluate(w, config: offline())
        XCTAssertEqual(f?.source?.vendor, "claude")
        XCTAssertEqual(f?.source?.sessionID, "52cefadb-1234")
        XCTAssertEqual(f?.source?.pid, 2061)
    }

    // MARK: - D3 Leak

    func testLeakDetectsMonotonicGrowth() {
        let w = window(name: "node", command: "node server.js", ppid: 4242,
                       spanSeconds: 600, sampleCount: 60,
                       cpuPercent: 5, threads: 4,
                       rssStartMB: 200, rssEndMB: 700)
        let f = LeakDetector().evaluate(w, config: .default)
        XCTAssertNotNil(f)
        XCTAssertEqual(f?.severity, .warning)
    }

    func testLeakIgnoresStableMemory() {
        let w = window(name: "node", command: "node server.js", ppid: 4242,
                       spanSeconds: 600, sampleCount: 60,
                       cpuPercent: 5, threads: 4,
                       rssStartMB: 400, rssEndMB: 405)
        XCTAssertNil(LeakDetector().evaluate(w, config: .default))
    }

    // MARK: - secret masking

    func testSecretMaskerHidesTokens() {
        let input = "node deploy.js --token=ghp_AbCdEf1234567890XyZ --url https://x.dev"
        let out = SecretMasker.mask(input)
        XCTAssertFalse(out.contains("AbCdEf1234567890XyZ"), "the token must not reach the clipboard")
        XCTAssertTrue(out.contains("https://x.dev"), "the rest of the command must stay readable")
    }

    func testSecretMaskerIsLinearOnPathologicalInput() {
        // The irony of the project: secret masking must not hang the way
        // the regex that gave rise to the whole app did.
        let evil = String(repeating: "sk-", count: 20_000)
        let started = Date()
        _ = SecretMasker.mask(evil)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0,
                          "masking must be linear")
    }

    // MARK: - titles

    func testPortExtraction() {
        let meta = ProcMeta(pid: 1, uid: 501, name: "node",
                            command: "npm exec expo start --port 8081 --lan",
                            startedAt: Date(), firstSeenAt: Date(),
                            originalPPID: 2, originalAncestry: [], agentEnv: nil, tty: nil)
        XCTAssertEqual(Titles.short(for: meta), "expo start :8081")
    }
}
