import Foundation

/// A recommendation: whether this is worth turning off, and why.
enum Advice: Sendable {
    case killNow(String)       // red — wasting resources right now
    case probablyStale(String) // orange — probably unnecessary
    case keep(String)          // green — running and in use
    case protected(String)     // hands off: this is your active session

    var actionable: Bool {
        switch self {
        case .killNow, .probablyStale: return true
        case .keep, .protected: return false
        }
    }

    var text: String {
        switch self {
        case .killNow(let s), .probablyStale(let s), .keep(let s), .protected(let s): return s
        }
    }
}

enum Advisor {
    /// The overriding rule: we never advise killing an agent process.
    /// It may be the session the user is working in right now — or even the one
    /// reading this recommendation.
    static func advise(finding: Finding, isAgentItself: Bool) -> Advice {
        if isAgentItself {
            return .protected(L("advice.protected.agent"))
        }
        switch finding.detector {
        case .spinner:
            return .killNow(L("advice.kill.spinner"))
        case .orphan:
            if finding.severity == .info { return .keep(L("advice.keep.orphan")) }
            return .probablyStale(L("advice.stale.orphan"))
        case .leak:
            return .probablyStale(L("advice.stale.leak"))
        }
    }
}
