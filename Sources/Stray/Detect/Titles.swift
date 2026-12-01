import Foundation

enum Titles {
    /// The session that is the source of a finding. The environment gives the session's PID;
    /// we check whether it is alive and fetch its terminal — because "ttys000" is an address
    /// to a human, while "PID 2061" is just a number.
    static func source(for meta: ProcMeta) -> SessionSource? {
        guard let env = meta.agentEnv else {
            // fallback: an ancestry line without the environment — we know "who", not "which"
            guard let vendor = meta.agentSession else { return nil }
            return SessionSource(vendor: vendor, sessionID: nil, pid: nil, alive: false, tty: nil)
        }
        let pid = env.agentPID
        let alive = pid.map(ProcessActions.isAlive) ?? false
        let tty = (alive ? pid : nil).flatMap(ProcScanner.controllingTTY)
        return SessionSource(vendor: env.vendor, sessionID: env.sessionID,
                             pid: pid, alive: alive, tty: tty)
    }

    /// A concise name for the list: "next dev :3111" instead of 200 characters of argv.
    static func short(for meta: ProcMeta) -> String {
        let cmd = meta.command
        for marker in ["next dev", "expo start", "vite", "metro", "webpack", "nodemon",
                       "jest", "pytest", "tsc", "rollup", "storybook"] {
            if cmd.containsLiteral(marker) {
                if let port = extractPort(cmd) { return "\(marker) :\(port)" }
                return marker
            }
        }
        return meta.name
    }

    /// Extracts the port number without a regex — deliberately, because this project came
    /// into being through catastrophic backtracking in somebody else's regex.
    private static func extractPort(_ cmd: String) -> String? {
        let tokens = cmd.split(separator: " ").map(String.init)
        for (i, t) in tokens.enumerated() {
            if (t == "-p" || t == "--port" || t == "-port"), i + 1 < tokens.count,
               Int(tokens[i + 1]) != nil {
                return tokens[i + 1]
            }
            if t.hasPrefix("--port="), let v = t.split(separator: "=").last, Int(v) != nil {
                return String(v)
            }
        }
        return nil
    }

    static func attribution(for meta: ProcMeta) -> String? {
        // The environment: a measurement. It works even for orphans, because it is inherited
        // across exec and survives the parent's death.
        if let env = meta.agentEnv {
            let who = meta.sessionLabel ?? env.vendor
            if let pid = env.agentPID, ProcessActions.isAlive(pid) {
                return L("attribution.env.live", who, pid)
            }
            if let pid = env.agentPID {
                return L("attribution.env.dead", who, pid)
            }
            return L("attribution.env", who)
        }
        if let agent = meta.agentSession {
            return L("attribution.agent", agent, meta.originalPPID)
        }
        guard !meta.originalAncestry.isEmpty else {
            // Stray started after the orphaning — there is no way to reconstruct the ancestry line.
            // From the next such process on there will be one, because we will see it while
            // its parent is alive.
            return meta.originalPPID <= 1 ? L("attribution.unknown") : nil
        }
        return L("attribution.parent", meta.originalAncestry.prefix(3).joined(separator: " ← "))
    }
}
