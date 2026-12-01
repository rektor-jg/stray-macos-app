import Foundation

extension StringProtocol {

    /// Substring search without the NSString bridge, without locale handling, and without allocation.
    ///
    /// `String.contains(_:)` with Foundation imported is NOT the standard library method —
    /// it is shadowed by `StringProtocol.contains`, which drops down to
    /// `range(of:options:range:locale:)`, i.e. a locale-aware comparison with
    /// canonical equivalence. Searching for an ASCII constant then costs a bridge and
    /// Unicode normalization.
    ///
    /// MEASURED on real command lines, searching for "/System/Library/":
    ///
    ///     contains          [Foundation]   2162 ns
    ///     range(of:.literal)                801 ns
    ///     containsLiteral                   216 ns   ← 10×
    ///
    /// This matters because `AgentSignatures.isAgent(name:command:)` calls it for EVERY one
    /// of ~500 processes on EVERY tick — together with `ProcessRules` and `Titles.short`
    /// that is several thousand calls per tick.
    ///
    /// Matching is byte for byte on UTF-8. For the needles we search for here — paths
    /// and tool names, pure ASCII — this is EXACTLY the semantics we want:
    /// "é" stored as a single code point and as "e" + accent must NOT count as the same,
    /// because they are two different paths on disk.
    func containsLiteral<S: StringProtocol>(_ needle: S) -> Bool {
        let n = needle.utf8, h = self.utf8
        guard let first = n.first, n.count <= h.count else { return n.isEmpty }
        var i = h.startIndex
        var remaining = h.count - n.count
        while true {
            if h[i] == first {
                var hi = h.index(after: i), ni = n.index(after: n.startIndex)
                while ni != n.endIndex, h[hi] == n[ni] {
                    hi = h.index(after: hi); ni = n.index(after: ni)
                }
                if ni == n.endIndex { return true }
            }
            // Stop at the last possible start position, not at the end of the haystack:
            // the needle would not fit any further anyway.
            if remaining == 0 { return false }
            remaining -= 1
            i = h.index(after: i)
        }
    }
}
