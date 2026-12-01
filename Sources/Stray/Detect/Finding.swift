import Foundation

/// An agent session as the source of findings.
struct SessionSource: Sendable, Hashable, Identifiable {
    let vendor: String        // "claude", "codex", …
    let sessionID: String?    // stable identifier, if known
    let pid: Int32?           // the session's PID, if known
    let alive: Bool           // whether this session is still running
    let tty: String?          // the session's terminal — the most readable address for a human

    var id: String { sessionID ?? pid.map { "\(vendor)-\($0)" } ?? vendor }

    /// "claude · ttys000 · PID 2061" — this is how the user finds that tab in the terminal.
    var label: String {
        var parts = [vendor]
        if let tty { parts.append(tty) }
        if let pid { parts.append("PID \(pid)") }
        return parts.joined(separator: " · ")
    }
}

enum Severity: Int, Comparable, Sendable {
    case info = 0      // visible in the list, does not alarm
    case warning = 1   // yellow badge
    case critical = 2  // red badge + notification

    static func < (a: Severity, b: Severity) -> Bool { a.rawValue < b.rawValue }
}

enum DetectorID: String, Sendable {
    case spinner = "D1"
    case orphan  = "D2"
    case leak    = "D3"

    var label: String {
        switch self {
        case .spinner: return L("detector.spinner")
        case .orphan:  return L("detector.orphan")
        case .leak:    return L("detector.leak")
        }
    }
}

struct Finding: Sendable, Identifiable {
    let detector: DetectorID
    let severity: Severity
    let pid: Int32
    let title: String        // e.g. "next dev :3111"
    let summary: String      // one line: what is wrong
    let detail: [String]     // evidence rows
    let attribution: String? // which session left this behind
    let reclaimBytes: UInt64 // how much memory comes back after the kill
    let command: String
    let startedAt: Date

    /// How many processes and how much memory will really disappear — `terminateTree` kills
    /// the WHOLE subtree.
    ///
    /// `reclaimBytes` answers the question "how much will I reclaim" and is zero for an orphan
    /// in use. The confirmation screen asks something else: what will cease to exist. These
    /// two numbers diverge in exactly this one case, and in it they MUST diverge.
    let descendants: Int
    let subtreeBytes: UInt64

    /// Whether killing it interrupts work someone is doing right now.
    /// Set by the detector, not inferred from the finding's severity — the severity may
    /// change meaning at the next rule change, and this question does not.
    let interruptsWork: Bool

    /// The agent session that left this process behind — the key for grouping in the UI.
    /// `nil` when we do not know the origin. Killing an orphan does not stop the session
    /// from producing more; the user must see WHO is littering.
    let source: SessionSource?

    /// Key for deduplication and cooldown. It must survive successive samples of the same problem.
    var id: String { "\(detector.rawValue):\(pid)" }
}
