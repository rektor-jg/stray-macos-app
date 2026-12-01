import Foundation

/// Process classification — answers the question "what even is this".
///
/// The most important file in the project even though it looks the most trivial: it decides
/// whether a detector speaks up about a legitimate build. A product that screams at every
/// compilation gets turned off within a week.
///
/// (Formerly `Whitelist` — the name described only half of what this type did, because it
/// also held the user's ignore list. That second role now lives in `IgnoreList`.)
enum ProcessRules {

    /// Tools that may burn 100% CPU for hours. A build is not a failure.
    private static let buildTools = [
        "xcodebuild", "swift-frontend", "swiftc", "clang", "ld", "gradle", "kotlinc",
        "cargo", "rustc", "go build", "webpack", "esbuild", "rollup", "turbo",
        "cmake", "ninja", "make", "javac", "dart", "flutter", "pod install",
    ]

    /// CLI processes whose orphaning is suspicious.
    private static let devTools: Set<String> = [
        "npm", "npx", "pnpm", "yarn", "bun", "node", "deno",
        "next", "vite", "metro", "expo", "nodemon", "webpack-dev-server",
        "python", "python3", "flask", "uvicorn", "gunicorn", "django",
        "rails", "puma", "php", "artisan", "jekyll", "hugo",
        "watchman", "tsc", "jest", "vitest", "storybook",
    ]

    static func isLongRunningBuild(_ command: String) -> Bool {
        let c = command.lowercased()
        return buildTools.contains { c.containsLiteral($0) }
    }

    static func isDevTool(_ command: String) -> Bool {
        // Match on WHOLE WORDS, so that "node" does not catch "/Applications/Nodegraph.app".
        //
        // We split the command line ONCE. Previously `split` sat inside the closure
        // passed to `devTools.contains`, so it ran afresh for EVERY one of the
        // 30 tokens — i.e. up to 30 passes over the whole command line, for every process,
        // on every tick. Measured: 100 ms of CPU per tick with 500 processes, even though
        // the function returned `false` for almost all of them.
        let words = Set(command.lowercased()
            .split(whereSeparator: { " /=".contains($0) })
            .map(String.init))
        return !words.isDisjoint(with: devTools)
    }

    /// EVERY GUI app has PPID 1, because launchd starts it.
    /// Without this filter the orphan detector would report the user's entire Dock.
    static func isGUIApp(_ command: String) -> Bool {
        command.containsLiteral(".app/Contents/")
            || command.hasPrefix("/System/")
            || command.hasPrefix("/Applications/")
            || command.containsLiteral("/Library/PrivateFrameworks/")
            || command.containsLiteral("XPCServices")
    }
}
