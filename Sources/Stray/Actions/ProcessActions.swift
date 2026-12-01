import Darwin
import Foundation

enum ProcessActions {

    /// Kills the WHOLE subtree, from the leaves up.
    ///
    /// Killing only the root (`npm`) would leave a running grandchild (`next-server`)
    /// with its 531 MB — and orphan it even more than it already was.
    /// We compute the tree afresh, because it may have changed since the last sample.
    @discardableResult
    static func terminateTree(pid: Int32, expectedStart: Date? = nil,
                              graceSeconds: TimeInterval = 5.0) -> Int {
        // PID-recycling guard: between the scan and the click the process may have died,
        // and the kernel may have handed the same number to something else entirely.
        // The start time is effectively unforgeable and costs one syscall.
        if let expectedStart, !startMatches(pid: pid, expected: expectedStart) { return 0 }
        let targets = subtree(of: pid)
        var killed = 0
        // from the leaves to the root — otherwise the parent gets to orphan its children
        for target in targets.reversed()
        where terminate(pid: target.pid, expectedStart: target.startedAt,
                        graceSeconds: graceSeconds) {
            killed += 1
        }
        return killed
    }

    /// A kill target: the PID TOGETHER WITH the start time that identifies it unambiguously.
    ///
    /// A PID alone is not an address. Between building the tree and signalling the last
    /// leaf, up to `graceSeconds` × the number of processes elapses — with a dozen or so
    /// processes, tens of seconds. In that time the kernel may hand the freed number
    /// to something else entirely.
    struct Target: Sendable, Equatable {
        let pid: Int32
        let startedAt: Date
    }

    /// Whether the process with this PID is still the same process we saw at scan time.
    static func startMatches(pid: Int32, expected: Date, tolerance: TimeInterval = 1.5) -> Bool {
        guard let (_, _, _, _, started) = ProcScanner.sample(pid, at: Date()) else { return false }
        return abs(started.timeIntervalSince(expected)) < tolerance
    }

    /// The root + all descendants, in order from the root down.
    ///
    /// We get the start time here for free — `sample` is called for every PID anyway,
    /// to read `ppid`. Without it the target list would be a list of bare numbers,
    /// and a number without a start time does not identify a process.
    static func subtree(of root: Int32) -> [Target] {
        var children: [Int32: [Int32]] = [:]
        var startedAt: [Int32: Date] = [:]
        let ownUID = getuid()
        for pid in ProcScanner.listPIDs() {
            guard let (metrics, uid, _, _, started) = ProcScanner.sample(pid, at: Date())
            else { continue }
            // We build the tree shape from ALL visible processes. Filtering out foreign ones
            // already here would sever a branch: our own grandchild hanging under someone
            // else's child would stop being reachable from the root and would survive
            // the subtree kill.
            children[metrics.ppid, default: []].append(pid)
            // Only a process with our own UID may be a TARGET. The start time is the only
            // thing that makes a PID an address, so its absence drops the process from the
            // target list — the same mechanism that filters out unreadable processes.
            //
            // `kill` would return EPERM anyway, so this is not patching a hole:
            // it narrows what this code AIMS at in the first place. `Sampler` has always
            // filtered by UID; this spot simply never had that filter.
            if uid == ownUID { startedAt[pid] = started }
        }
        var order: [Int32] = [root]
        var frontier = children[root] ?? []
        var depth = 0
        while !frontier.isEmpty && depth < 12 {
            order.append(contentsOf: frontier)
            frontier = frontier.flatMap { children[$0] ?? [] }
            depth += 1
        }
        // A process that could not be sampled drops out of the list: if its start time
        // cannot be read, it cannot be addressed safely.
        return order.compactMap { pid in startedAt[pid].map { Target(pid: pid, startedAt: $0) } }
    }

    /// Politely first, then firmly. Works without root on processes with our own UID.
    ///
    /// We check the start time BEFORE EVERY signal, not once for the whole tree.
    /// The second check, right before SIGKILL, guards the sharpest case:
    /// the target died a second after SIGTERM and someone else's new process already
    /// sits under its number. The loop below only asks "is this number alive" — for
    /// a recycled number the answer is "yes", and without this gate SIGKILL would go
    /// to a bystander.
    @discardableResult
    static func terminate(pid: Int32, expectedStart: Date? = nil,
                          graceSeconds: TimeInterval = 5.0) -> Bool {
        // The last gate before a signal — and the only one every signal in this program
        // passes through. `subtree` filters foreign processes out of the target list, but
        // `terminate` is also called directly, so the guarantee must live here, not
        // one floor up.
        guard isOwnProcess(pid) else { return false }
        if let expectedStart, !startMatches(pid: pid, expected: expectedStart) { return false }
        guard kill(pid, SIGTERM) == 0 else { return false }
        let deadline = Date().addingTimeInterval(graceSeconds)
        while Date() < deadline {
            if kill(pid, 0) != 0 { return true }   // no longer alive
            usleep(200_000)
        }
        // Our target is gone and someone else took the number — job done, no signal sent.
        if let expectedStart, !startMatches(pid: pid, expected: expectedStart) { return true }
        return kill(pid, SIGKILL) == 0
    }

    static func isAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

    /// Whether this process belongs to us. `nil` from `sample` (a foreign or unreadable
    /// process) means "no" — no answer is never consent.
    static func isOwnProcess(_ pid: Int32) -> Bool {
        guard let sampled = ProcScanner.sample(pid, at: Date()) else { return false }
        return sampled.1 == getuid()
    }

    /// On-demand diagnosis: /usr/bin/sample needs no privileges for our own UID.
    /// This is the product's differentiator — the jump from "something is eating CPU"
    /// to "stuck in the regex engine".
    static func sampleStack(pid: Int32, seconds: Int = 2) -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        task.arguments = ["\(pid)", "\(seconds)", "-mayDie"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return String(data: data, encoding: .utf8)
    }

    /// Translates stack frames into a human-readable cause.
    /// The list grows with experience — the first entry comes from the incident
    /// that gave rise to this project.
    static func explain(stack: String) -> String? {
        let signatures: [(needle: String, meaning: String)] = [
            ("sre_match",        L("stack.regex")),
            ("_sre",             L("stack.regex")),
            ("RegExp",           L("stack.regex.js")),
            ("malloc",           L("stack.malloc")),
            ("gc_collect",       L("stack.gc")),
            ("__psynch_cvwait",  L("stack.mutex")),
            ("read",             L("stack.io")),
            ("json",             L("stack.json")),
        ]
        for s in signatures where stack.containsLiteral(s.needle) { return s.meaning }
        return nil
    }

    /// A report to paste to the agent that wrote this code.
    static func report(for finding: Finding, stack: String? = nil) -> String {
        var lines = [
            "## Stray — \(finding.detector.label) (\(finding.detector.rawValue))",
            "",
            "**\(finding.title)** · PID \(finding.pid)",
            finding.summary,
            "",
        ]
        lines += finding.detail.map { "- \($0)" }
        if let a = finding.attribution { lines += ["", L("report.origin", a)] }
        lines += ["", "```", SecretMasker.mask(finding.command), "```"]

        if let stack {
            if let why = explain(stack: stack) {
                lines += ["", L("report.diagnosis", why)]
            }
            let head = stack.split(separator: "\n").prefix(40).joined(separator: "\n")
            lines += ["", "<details><summary>\(L("report.stack"))</summary>", "", "```",
                      SecretMasker.mask(head), "```", "</details>"]
        }
        return lines.joined(separator: "\n")
    }
}

/// Process command lines regularly contain API keys and tokens.
/// Stray reads them, so it must not hand them to the clipboard in plain form.
enum SecretMasker {
    /// The patterns are deliberately LINEAR — no nested quantifiers.
    /// It would be embarrassing if a tool for detecting catastrophic backtracking
    /// hung on it itself.
    /// Prefixes of tokens with a recognizable shape.
    private static let prefixes = [
        "sk-", "sk_live_", "sk_test_", "ghp_", "gho_", "ghu_", "ghs_", "ghr_",
        "github_pat_", "glpat-", "AKIA", "ASIA", "xoxb-", "xoxp-", "xoxa-", "xapp-",
        "AIza", "ya29.", "npm_", "hf_", "dop_v1_", "shpat_", "SG.", "rk_live_",
    ]

    /// Parameter names that are followed by a secret with no prefix of its own.
    /// Both forms — with `=` and with a space — because both are in everyday use.
    private static let keywords = [
        "Bearer ", "--token=", "--token ", "--api-key=", "--api-key ", "--apikey=",
        "--secret=", "--secret ", "--password=", "--password ", "--auth=",
        "--hf-token ", "--access-token=", "--access-token ",
        "TOKEN=", "SECRET=", "API_KEY=", "APIKEY=", "PASSWORD=", "ACCESS_TOKEN=",
    ]

    static func mask(_ text: String) -> String {
        var out = text
        for prefix in prefixes { out = maskAfter(prefix, in: out) }
        for keyword in keywords { out = maskAfter(keyword, in: out) }
        return out
    }

    /// Character-by-character scan — linear complexity, zero backtracking.
    private static func maskAfter(_ prefix: String, in text: String) -> String {
        guard text.containsLiteral(prefix) else { return text }
        var result = ""
        var rest = Substring(text)
        while let range = rest.range(of: prefix, options: .literal) {
            result += rest[rest.startIndex..<range.upperBound]
            var idx = range.upperBound
            var consumed = 0
            while idx < rest.endIndex, isTokenChar(rest[idx]) { idx = rest.index(after: idx); consumed += 1 }
            if consumed >= 8 { result += "…[masked]" } else { result += rest[range.upperBound..<idx] }
            rest = rest[idx...]
        }
        return result + rest
    }

    private static func isTokenChar(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "_" || c == "-" || c == "."
    }
}
