import Foundation
import SwiftUI

/// Ties together sampling, detectors and policy. The only state the UI sees.
@MainActor
final class Engine: ObservableObject {
    /// One instance per app — the engine starts when the process launches,
    /// not when the window is first opened.
    static let shared = Engine()

    @Published private(set) var findings: [Finding] = []
    @Published private(set) var tracked: [TrackedProcess] = []
    @Published private(set) var selfCostMillis: Double = 0
    @Published private(set) var trackedCount: Int = 0
    @Published private(set) var live = LiveFootprint()
    @Published private(set) var today = DailyFootprint(day: FootprintLedger.dayKey())
    @Published private(set) var weekCPUHours: Double = 0
    @Published private(set) var diskReport: DiskReport?
    @Published private(set) var diskStage: String?
    @Published private(set) var isDeleting = false
    @Published var lastCleanup: (freed: UInt64, skipped: Int)?

    /// Demo mode: state from `DemoState`, no sampling and no actions on the system.
    /// PIDs and paths in the demo are made up — a signal or a deletion would hit something real.
    private(set) var isDemo = false

    private let sampler = Sampler()
    private let ledger = FootprintLedger()
    private let policy = Policy()
    private let detectors: [Detector] = [SpinnerDetector(), OrphanDetector(), LeakDetector()]
    private var config = DetectorConfig.default
    private var timer: Timer?
    private let queue = DispatchQueue(label: "app.stray.sampler", qos: .utility)

    /// A separate queue for actions that BLOCK the thread for seconds.
    ///
    /// `ProcessActions.terminate` waits up to 5 s for EACH process individually (SIGTERM,
    /// then escalation to SIGKILL), and `sample` launches an external program for 2 s.
    /// On the sampler queue — a single, serial one — that meant freezing sampling
    /// for the duration of the whole action: killing a desktop app with eight helper
    /// processes is up to 45 s without a single sample, with the clock in the UI standing still.
    ///
    /// The ledger stays on the sampler queue. Its single-threadedness is the only thing that makes
    /// access to it safe, so the write goes back there via a hop, not along with the action.
    private let actions = DispatchQueue(label: "app.stray.actions", qos: .userInitiated)

    /// Tracked processes WITHOUT those already shown above as a finding.
    ///
    /// The same process in two sections of one screen reads as two problems,
    /// and the finding says everything the list row says, plus why.
    var trackedOther: [TrackedProcess] {
        let flagged = Set(findings.map(\.pid))
        return tracked.filter { !flagged.contains($0.pid) }
    }

    var criticalCount: Int { findings.filter { $0.severity == .critical }.count }
    var warningCount: Int { findings.filter { $0.severity == .warning }.count }

    var reclaimableBytes: UInt64 {
        findings.reduce(0) { $0 + $1.reclaimBytes }
    }

    /// Findings grouped by the session that left them.
    ///
    /// "2 orphans, 818 MB" says what to clean up. "Session ttys000 left 2 servers,
    /// 818 MB — still running" says who is making the mess. Killing an orphan won't stop the session
    /// from leaving the next one, so the user has to see the source.
    struct SourceGroup: Identifiable {
        let source: SessionSource?      // nil = origin unknown
        let findings: [Finding]
        var id: String { source?.id ?? "unknown" }
        var reclaimBytes: UInt64 { findings.reduce(0) { $0 + $1.reclaimBytes } }
    }

    var groupedBySource: [SourceGroup] {
        var buckets: [String: (SessionSource?, [Finding])] = [:]
        for f in findings {
            let key = f.source?.id ?? "unknown"
            buckets[key, default: (f.source, [])].1.append(f)
        }
        return buckets.values
            .map { SourceGroup(source: $0.0, findings: $0.1) }
            .sorted { a, b in
                // known sources before unknown ones, then by size
                if (a.source == nil) != (b.source == nil) { return a.source != nil }
                return a.reclaimBytes > b.reclaimBytes
            }
    }

    /// Recommendations sorted from most worth acting on.
    var actionable: [(Finding, Advice)] {
        findings
            .map { ($0, Advisor.advise(finding: $0, isAgentItself: AgentSignatures.isAgent($0.title))) }
            .filter { $0.1.actionable }
            .sorted { $0.0.reclaimBytes > $1.0.reclaimBytes }
    }

    func start() {
        tick()
        // The disk scan takes ~20 s, so once at startup in the background and then on demand.
        scanDisk()
        timer = Timer.scheduledTimer(withTimeInterval: Sampler.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    func stop() { timer?.invalidate(); timer = nil }

    /// Instead of `start()`: loads the fixed demo state and nothing else.
    func startDemo() {
        isDemo = true
        let d = DemoState.make()
        findings = d.findings
        tracked = d.tracked
        live = d.live
        today = d.today
        weekCPUHours = d.weekCPUHours
        diskReport = d.disk
        trackedCount = d.trackedCount
        selfCostMillis = d.selfCostPercent
        MenuBarState.shared.update(findings: findings)
    }

    private func tick() {
        let cfg = config
        queue.async { [weak self] in
            guard let self else { return }
            let windows = self.sampler.tick()
            let raw = windows.compactMap { w in
                self.detectors.compactMap { $0.evaluate(w, config: cfg) }.first
            }
            self.ledger.record(windows: windows)
            let cost = self.sampler.selfCPUPercent
            let tracked = self.sampler.trackedCount
            let trackedList = self.ledger.tracked
            let live = self.ledger.live
            let today = self.ledger.today
            let week = self.ledger.weekCPUHours
            Task { @MainActor in
                self.findings = self.policy.filter(raw)
                self.selfCostMillis = cost
                self.trackedCount = tracked
                self.tracked = trackedList
                self.live = live
                self.today = today
                self.weekCPUHours = week
                // The icon has its OWN object and publishes only when the state changes —
                // see `MenuBarState`. While `StrayApp` read it straight from the engine,
                // every tick rebuilt the `MenuBarExtra` scene.
                MenuBarState.shared.update(findings: self.findings)
                self.notifyIfNeeded()
            }
        }
    }

    private func notifyIfNeeded() {
        for finding in findings where policy.shouldNotify(finding) {
            Notifier.post(finding)
        }
    }

    // MARK: - actions from the UI

    /// Kill — ONE path for both lists.
    ///
    /// Previously there were two, identical in content, differing only in where they got the
    /// bytes from. Two copies of the same thing meant two places to fix and one
    /// that gets forgotten.
    ///
    /// Called EXCLUSIVELY from `KillConfirmCard`. There is no second way in the program
    /// to send a signal, and there shouldn't be: every "Kill" button opens a confirmation.
    func kill(_ subject: KillSubject) {
        // Demo: the row disappears as after a real kill, but no signal goes out.
        if isDemo {
            tracked.removeAll { $0.pid == subject.pid }
            findings.removeAll { $0.pid == subject.pid }
            return
        }
        let pid = subject.pid
        let reclaimed = subject.subtreeBytes
        let started = subject.startedAt
        actions.async { [weak self] in
            let killed = ProcessActions.terminateTree(pid: pid, expectedStart: started)
            guard let self, killed > 0 else { return }
            self.queue.async { self.ledger.recordKill(reclaimed: reclaimed) }
            Task { @MainActor in
                self.policy.forget(pid: pid)
                self.tracked.removeAll { $0.pid == pid }
                self.findings.removeAll { $0.pid == pid }
            }
        }
    }

    /// Deletion goes through DiskActions, which re-validates every item right before
    /// removal — a report can be several minutes old, and the world may have changed.
    func deleteDisk(_ items: [DiskItem], permanent: Bool) {
        guard !items.isEmpty, !isDeleting else { return }
        if isDemo {
            let removed = Set(items.map(\.path))
            diskReport?.items.removeAll { removed.contains($0.path) }
            lastCleanup = (items.reduce(0) { $0 + $1.bytes }, 0)
            return
        }
        isDeleting = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var freed: UInt64 = 0
            var skipped = 0
            var removed = Set<String>()
            for item in items {
                do {
                    let bytes = permanent
                        ? try DiskActions.deletePermanently(item)
                        : try DiskActions.trash(item)
                    freed += bytes
                    removed.insert(item.path)
                } catch {
                    skipped += 1
                }
            }
            Task { @MainActor in
                guard let self else { return }
                if freed > 0 { self.ledgerRecordDiskCleanup(freed) }
                self.diskReport?.items.removeAll { removed.contains($0.path) }
                self.lastCleanup = (freed, skipped)
                self.isDeleting = false
                self.today = self.currentToday()
            }
        }
    }

    private func ledgerRecordDiskCleanup(_ freed: UInt64) { ledger.recordDiskCleanup(freed: freed) }
    private func currentToday() -> DailyFootprint { ledger.today }

    func scanDisk() {
        guard !isDemo, diskStage == nil else { return }
        diskStage = "start"
        let onStage: @Sendable (String) -> Void = { [weak self] stage in
            Task { @MainActor in self?.diskStage = stage }
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let report = DiskScanner.scan(progress: onStage)
            Task { @MainActor in
                self?.diskReport = report
                self?.diskStage = nil
            }
        }
    }

    func ignore(_ finding: Finding) {
        // The ignore list is persistent — the demo has no right to pollute it.
        if !isDemo { IgnoreList.add(finding.command) }
        findings.removeAll { $0.id == finding.id }
    }

    /// Builds the report and puts it on the clipboard. For D1 it adds a stack from `sample`.
    func copyReport(_ finding: Finding) {
        // `sample` on a made-up PID would hit someone else's process.
        guard !isDemo else { return }
        actions.async {
            let stack = finding.detector == .spinner
                ? ProcessActions.sampleStack(pid: finding.pid)
                : nil
            let text = ProcessActions.report(for: finding, stack: stack)
            Task { @MainActor in
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
            }
        }
    }
}
