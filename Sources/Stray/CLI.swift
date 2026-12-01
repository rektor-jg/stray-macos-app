import Foundation

/// `--scan` mode: a one-off pass printed to stdout.
///
/// It exists so that the detectors can be tested on a live system without a GUI —
/// and to prove that they work before even a single view exists.
enum CLI {

    /// `--clean` mode: a dry run ONLY. Deletion lives in the GUI, because that is where the
    /// confirmation screen is — a tool that deletes gigabytes with a single flag
    /// in a terminal will sooner or later do it to someone by mistake.
    static func cleanDryRun() {
        let report = DiskScanner.scan { stage in
            FileHandle.standardError.write("\r  \(stage)…            ".data(using: .utf8)!)
        }
        FileHandle.standardError.write("\r".data(using: .utf8)!)

        print(L("cli.dryrun.title") + "\n")
        var total: UInt64 = 0
        for item in report.items where item.safeToDelete {
            let deletable = DiskActions.deletableBytes(item)
            let blocked = item.bytes > deletable ? item.bytes - deletable : 0
            total += deletable
            print("  × \(pad(item.displayName, 38)) \(byteString(deletable))")
            if blocked > 0 {
                print("      " + L("cli.skipped", byteString(blocked),
                                     L("disk.confirm.scratchpad")))
            }
            if let err = validationError(item) {
                print("      ! \(err)")
            }
        }
        print("\n  " + L("disk.confirm.total", byteString(total)))

        let protected = report.items.filter { !$0.safeToDelete }
        if !protected.isEmpty {
            print("\n" + L("cli.dryrun.protected") + "\n")
            for item in protected {
                print("  · \(pad(item.displayName, 38)) \(byteString(item.bytes))")
                print("      \(item.note)")
            }
        }
    }

    private static func validationError(_ item: DiskItem) -> String? {
        do { try DiskActions.validate(item); return nil }
        catch { return error.localizedDescription }
    }


    /// `--footprint` mode: the same numbers that the Overview screen shows.
    static func footprint(seconds: Int = 12) {
        let sampler = Sampler()
        let ledger = FootprintLedger()
        let ticks = max(2, seconds / Int(Sampler.interval))
        for i in 0..<ticks {
            ledger.record(windows: sampler.tick())
            FileHandle.standardError.write(
                ("\r" + L("cli.sample", i + 1, ticks) + "   ").data(using: .utf8)!)
            if i < ticks - 1 { Thread.sleep(forTimeInterval: Sampler.interval) }
        }
        FileHandle.standardError.write("\r".data(using: .utf8)!)

        let live = ledger.live
        // Labels are translated, so the column width has to be aligned in code,
        // and not with spaces typed into the string — "Memory:" and its translations differ in length.
        let w = 17
        let indent = String(repeating: " ", count: w + 3)
        print(L("cli.footprint.title") + "\n")
        print("── " + L("cli.section.now"))
        print("   \(pad(L("cli.label.aiprocesses"), w))\(live.totalProcesses)")
        print(indent + L("cli.breakdown", live.cliSessions, live.desktopProcesses,
                         live.helperProcesses, live.descendantProcesses))
        print("   \(pad(L("cli.label.cpu"), w))" + String(format: "%.0f%%", live.cpuPercent))
        print("   \(pad(L("cli.label.memory"), w))\(byteString(live.rssBytes))")
        if live.unattributed > 0 {
            print("   \(pad(L("cli.label.unattributed"), w))"
                  + L("cli.unattributed.value", live.unattributed,
                      byteString(live.unattributedRSSBytes)))
            print(indent + L("cli.unattributed.note"))
        }
        print("")
        print("── " + L("cli.section.today", ledger.today.day))
        print("   \(pad(L("cli.label.cputime"), w))" + String(format: "%.2f h", ledger.today.cpuHours))
        print("   \(pad(L("cli.label.peakmem"), w))\(byteString(ledger.today.peakRSSBytes))")
        print("   \(pad(L("cli.label.reclaimed"), w))"
              + L("cli.reclaimed.value", byteString(ledger.today.reclaimedBytes),
                  ledger.today.killedProcesses))
        print("\n── " + L("cli.section.week"))
        print("   \(pad(L("cli.label.cputime"), w))" + String(format: "%.2f h", ledger.weekCPUHours))
        // deliberately no save(): CLI mode only observes, and saving belongs to the running app
    }


    /// `--disk` mode: a scan of the space taken by AI, split by confidence level.
    static func disk() {
        let report = DiskScanner.scan { stage in
            FileHandle.standardError.write(
                ("\r  " + L("cli.scanning", stage) + "…            ").data(using: .utf8)!)
        }
        FileHandle.standardError.write("\r".data(using: .utf8)!)

        print(L("cli.disk.title") + "\n")
        for conf in [Confidence.measured, .traced, .inferred] {
            let items = report.items.filter { $0.confidence == conf }
            guard !items.isEmpty else { continue }
            print("── \(conf.label.uppercased()) — \(byteString(report.total(conf)))")
            print("   \(conf.explanation)")
            for item in items.prefix(8) {
                let mark = item.safeToDelete ? "×" : " "
                print("   \(mark) \(pad(item.displayName, 34)) \(byteString(item.bytes))")
                print("       \(item.note)")
            }
            print("")
        }
        print("── " + L("cli.disk.summary"))
        for (cat, bytes) in report.byCategory() {
            print("   \(pad(cat.label, 20)) \(byteString(bytes))")
        }
        print("")
        print("   " + L("cli.disk.totalseen", byteString(report.grandTotal)))
        print("   " + L("cli.disk.safe", byteString(report.reclaimable)))
        print("   " + L("cli.disk.duration", report.durationSeconds))
    }

    private static func pad(_ s: String, _ n: Int) -> String {
        s.count >= n ? String(s.prefix(n)) : s + String(repeating: " ", count: n - s.count)
    }

    static func scan(seconds: Int = 12) {
        let sampler = Sampler()
        // The ledger is here only to get the list of tracked processes with the same
        // classification the GUI uses. It saves nothing: 4 ticks is too few
        // for `record` to reach `save()`.
        let ledger = FootprintLedger()
        let detectors: [Detector] = [SpinnerDetector(), OrphanDetector(), LeakDetector()]
        // Detectors need a time window, not a single sample — we collect several.
        var windows: [ProcWindow] = []
        let ticks = max(2, seconds / Int(Sampler.interval))
        for i in 0..<ticks {
            windows = sampler.tick()
            ledger.record(windows: windows)
            FileHandle.standardError.write(
                ("\r" + L("cli.sample", i + 1, ticks)
                 + String(format: "  (%.1f ms, ", sampler.lastScanMillis)
                 + L("cli.processes", sampler.trackedCount) + ")   ").data(using: .utf8)!)
            if i < ticks - 1 { Thread.sleep(forTimeInterval: Sampler.interval) }
        }
        FileHandle.standardError.write("\n\n".data(using: .utf8)!)

        // In CLI mode we deliberately relax the D1/D3 time threshold: we won't collect 90 s of history
        // in a 12-second pass. The signature (1 thread, 0 wakeups, 0 I/O) stays unchanged.
        var cfg = DetectorConfig.default
        cfg.spinnerMinSpan = Double(seconds) - Sampler.interval - 1
        cfg.leakMinSpan = cfg.spinnerMinSpan

        let findings = windows
            .compactMap { w in detectors.compactMap { $0.evaluate(w, config: cfg) }.first }
            .sorted { $0.severity > $1.severity }

        guard !findings.isEmpty else {
            print(L("cli.clean", sampler.trackedCount))
            printTracked(ledger.tracked)
            return
        }

        // Grouping by source session — same as in the Processes tab.
        var groups: [String: (SessionSource?, [Finding])] = [:]
        for f in findings { groups[f.source?.id ?? "?", default: (f.source, [])].1.append(f) }
        let ordered = groups.values.sorted { ($0.0 != nil ? 0 : 1, -$0.1.count) < ($1.0 != nil ? 0 : 1, -$1.1.count) }

        for (source, members) in ordered {
            let mb = Double(members.reduce(0) { $0 + $1.reclaimBytes }) / 1_048_576
            if let s = source {
                print("── \(s.label)  \(s.alive ? L("source.alive") : L("source.dead"))  ·  \(L("source.summary", members.count, String(format: "%.0f MB", mb)))")
            } else {
                print("── \(L("source.unknown"))  ·  \(L("source.summary", members.count, String(format: "%.0f MB", mb)))")
            }
        for f in members {
            let mark = f.severity == .critical ? "[!]" : (f.severity == .warning ? "[?]" : "[ ]")
            print("\(mark) \(f.title) · PID \(f.pid)")
            print("    \(f.summary)")
            for d in f.detail { print("      · \(d)") }
            if let a = f.attribution { print("      ↳ \(a)") }
            print("      $ \(SecretMasker.mask(String(f.command.prefix(100))))")
            print("")
        }
        }
        let mb = Double(findings.reduce(0) { $0 + $1.reclaimBytes }) / 1_048_576
        print(L("cli.total", findings.count, mb))
        // CPU measured via rusage on itself; wall-clock time given separately,
        // because it is a different quantity and confusing them was a bug in the previous version.
        printTracked(ledger.tracked.filter { p in !findings.contains { $0.pid == p.pid } })
        print(L("cli.selfcost", sampler.selfCPUPercent, sampler.medianScanMillis,
                sampler.coldStartMillis))
    }

    /// The list of live AI processes — the same content the Processes tab shows
    /// below the findings. Without it, "All clear" could not be told apart from a broken scanner.
    private static func printTracked(_ tracked: [TrackedProcess]) {
        guard !tracked.isEmpty else { return }
        let total = tracked.reduce(UInt64(0)) { $0 + $1.rssBytes }
        print("\n── \(L("proc.tracked").uppercased())  ·  \(L("proc.tracked.summary", tracked.count, byteString(total)))")
        for p in tracked {
            let cpu = p.cpuPercent >= 1
                ? String(format: "%4.0f%%", p.cpuPercent)
                : (p.cpuPercent > 0.05 ? String(format: "%4.1f%%", p.cpuPercent) : "   0%")
            let origin = p.source.map { "\(p.kind.label) · \($0.label)" } ?? p.kind.label
            print("   \(pad(p.title, 26)) PID \(pad(String(p.pid), 7))\(pad(byteString(p.rssBytes), 9))\(cpu)  \(origin)")
        }
    }
}
