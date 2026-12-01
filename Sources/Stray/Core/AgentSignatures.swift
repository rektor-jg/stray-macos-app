import Foundation

/// The kind of agent process. "13 agents" rightly raised eyebrows: it mixed
/// three real CLI sessions, a browser bridge, and the helper processes of a
/// desktop app. "3 sessions + Claude.app" is honest and immediately answers
/// the question "how is that possible".
enum AgentKind: Sendable {
    case cliSession     // the kind that leaves orphans behind
    case desktopApp     // Claude.app, Cursor.app and their helper processes
    case helper         // bridges, XPC, crashpad — infrastructure, not a session
}

enum AgentSignatures {
    /// Classification by binary path. A CLI session is only a process outside an `.app` bundle
    /// that has a controlling terminal — the rest is an app or its infrastructure.
    static func kind(name: String, command: String, tty: String?) -> AgentKind? {
        guard isAgent(name: name, command: command) else { return nil }
        if command.containsLiteral(".app/Contents/") { return .desktopApp }
        let n = name.lowercased()
        if n.contains("helper") || n.contains("crashpad") { return .helper }
        return tty != nil ? .cliSession : .helper
    }

    /// Exact agent binary names. Matching is strict, not prefix-based.
    ///
    /// The prefix was a bug here: `"cursoruiviewservice".hasPrefix("cursor")` matches,
    /// and `CursorUIViewService` is an Apple system service for the text cursor
    /// (`/System/Library/PrivateFrameworks/TextInputUIMacHelper.framework`), not the Cursor editor.
    /// As a result, Apple's service was being counted as an AI process.
    static let exactNames: Set<String> = [
        "claude", "claude.exe", "codex", "cursor", "aider", "copilot",
        "gemini", "opencode", "goose", "crush",
    ]

    /// Helper processes of desktop apps. A prefix is safe here,
    /// because it spans two words — no system service is named "claude helper".
    static let helperPrefixes = ["claude helper", "cursor helper", "codex helper"]

    static func isAgent(_ name: String) -> Bool {
        let n = name.lowercased()
        return exactNames.contains(n) || helperPrefixes.contains { n.hasPrefix($0) }
    }

    /// The path-based version — stronger, because it rejects anything that came from the system.
    /// Apple does not ship AI agents, so no process under `/System/` is one.
    static func isAgent(name: String, command: String) -> Bool {
        guard !command.hasPrefix("/System/"), !command.containsLiteral("/System/Library/") else {
            return false
        }
        return isAgent(name)
    }
}
