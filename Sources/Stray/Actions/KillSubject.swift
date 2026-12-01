import Foundation

/// Exactly what disappears when "Kill" is pressed — a single input for the confirmation screen.
///
/// It exists because ONLY the tracked list had a confirmation. Findings were killed with a
/// single click, on the grounds that the reason sits right next to the button — and for D1
/// that is true. It does not cover the case where the reason is an orphan WITH ESTABLISHED
/// CONNECTIONS, though: `OrphanDetector` lowers its severity to `.info` precisely because
/// something is using it, and yet the button next to it killed it without asking. The most
/// dangerous click in the app was the only one that did not ask for an opinion.
///
/// The type is shared on purpose. Two confirmation cards would drift apart at the first
/// change to the warning text, and both would look plausible.
struct KillSubject: Identifiable {
    enum Origin {
        case tracked(TrackedProcess.Kind)
        case finding(DetectorID)
    }

    let pid: Int32
    let title: String
    let startedAt: Date
    let descendants: Int
    /// Memory of the WHOLE subtree — not `reclaimBytes`.
    ///
    /// For an orphan that is "in use", `reclaimBytes` is zero, and that is correct: we do not
    /// promise a reclaim from a process somebody is using. The confirmation screen answers
    /// a different question, though — how much memory will DISAPPEAR — and there a zero
    /// would simply be untrue.
    let subtreeBytes: UInt64
    let source: SessionSource?
    let origin: Origin
    /// Whether killing it interrupts work someone is doing right now.
    let interrupts: Bool

    var id: Int32 { pid }

    var kindLabel: String {
        switch origin {
        case .tracked(let kind):     return kind.label
        case .finding(let detector): return detector.label
        }
    }

    init(_ process: TrackedProcess) {
        pid = process.pid
        title = process.title
        startedAt = process.startedAt
        descendants = process.descendants
        subtreeBytes = process.subtreeBytes
        source = process.source
        origin = .tracked(process.kind)
        switch process.kind {
        case .cliSession, .desktopApp:              interrupts = true
        case .helper, .descendant, .unattributed:   interrupts = false
        }
    }

    init(_ finding: Finding) {
        pid = finding.pid
        title = finding.title
        startedAt = finding.startedAt
        descendants = finding.descendants
        subtreeBytes = finding.subtreeBytes
        source = finding.source
        origin = .finding(finding.detector)
        interrupts = finding.interruptsWork
    }

    /// A warning calibrated to what is being killed. A single generic "are you sure?"
    /// gets ignored by the third time.
    var warning: String? {
        switch origin {
        case .tracked(let kind):
            switch kind {
            case .cliSession:   return L("kill.warn.cli", source?.label ?? title)
            case .desktopApp:   return L("kill.warn.desktop")
            case .helper:       return L("kill.warn.helper")
            case .unattributed: return L("kill.warn.unattributed")
            case .descendant:   return respawnWarning
            }
        case .finding:
            // "In use" beats everything else: it is the only variant in which we kill something
            // that is serving someone right now.
            if interrupts { return L("kill.warn.inuse") }
            return respawnWarning
        }
    }

    /// A parent session that is still alive will simply start it again —
    /// killing a descendant without stopping the source is sweeping it under the rug.
    private var respawnWarning: String? {
        guard let source, source.alive else { return nil }
        return L("kill.warn.respawn", source.label)
    }
}
