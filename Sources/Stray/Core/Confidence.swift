import Foundation

/// How confidently we can say that something belongs to AI.
///
/// This distinction is the most important thing here. It is easy to write an app that shows a huge
/// "AI took 40 GB from you" figure — and lies, because it adds in the entire npm cache of the last five years.
/// Figures from different confidence levels NEVER add up into one without a label.
enum Confidence: Int, Comparable, Sendable, CaseIterable {
    /// Measured directly: the agent process, its live subtree, its own directories.
    case measured = 2
    /// Traced: we recorded the ancestor chain, or the path points into the agent's working directory.
    case traced = 1
    /// Inferred from circumstantial evidence: the project contains traces of an agent, so its artifacts
    /// were probably created with its involvement. This is not a measurement.
    case inferred = 0

    static func < (a: Confidence, b: Confidence) -> Bool { a.rawValue < b.rawValue }

    var label: String {
        switch self {
        case .measured: return L("confidence.measured")
        case .traced:   return L("confidence.traced")
        case .inferred: return L("confidence.inferred")
        }
    }

    var explanation: String {
        switch self {
        case .measured: return L("confidence.measured.why")
        case .traced:   return L("confidence.traced.why")
        case .inferred: return L("confidence.inferred.why")
        }
    }
}
