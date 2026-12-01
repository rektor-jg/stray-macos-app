import Foundation

/// Disk scan. Measured: `du -sk` on a 25 GB DerivedData directory takes ~3 s,
/// so this is an on-demand operation and once a day in the background — never in the sampling loop.
enum DiskScanner {

    /// Paths whose presence reveals that the working directory belonged to an agent.
    private static let agentPathMarkers = [
        "/scratchpad/", "/.claude/worktrees/", "/claude-",
        "/.codex/", "/.cursor/",
    ]

    /// Files whose presence in a repo suggests an agent worked there.
    private static let agentProjectMarkers = ["CLAUDE.md", ".claude", ".cursor", "AGENTS.md"]

    static func scan(progress: (@Sendable (String) -> Void)? = nil) -> DiskReport {
        let started = Date()
        var report = DiskReport()
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        // 1. Directories owned directly by agents — direct measurement.
        progress?(L("disk.stage.agents"))
        let agentDirs: [(String, String, Bool, String)] = [
            ("\(home)/.claude/projects", "~/.claude/projects", false,
             L("disk.note.transcripts")),
            // Copies of files from before an edit are user data, not cache — the ability to undo
            // changes rests on them, so they are not included in "clean up everything".
            ("\(home)/.claude/file-history", "~/.claude/file-history", false,
             L("disk.note.filehistory")),
            ("\(home)/.claude/image-cache", "~/.claude/image-cache", true, L("disk.note.imagecache")),
            ("\(home)/.codex", "~/.codex", false, L("disk.note.codex")),
            (FileMeasure.scratchpadRoot, L("disk.name.scratchpads"), true,
             L("disk.note.scratchpads")),
        ]
        let agentSizes = FileMeasure.sizes(agentDirs.map(\.0))
        for (path, name, safe, note) in agentDirs {
            guard let bytes = agentSizes[path], bytes > 0 else { continue }
            report.items.append(DiskItem(
                path: path, displayName: name, bytes: bytes,
                category: .agentData, confidenceRaw: Confidence.measured.rawValue,
                safeToDelete: safe, note: note,
                suggestedCommand: suggestedCleanup(path: path, safe: safe)))
        }

        // 2. DerivedData — one directory per project, verifying whether the project still exists.
        progress?(L("disk.stage.derived"))
        report.items.append(contentsOf: scanDerivedData(home: home))

        // 3. Package caches — inferred. There is no way to separate how much of this
        //    came from the agent's work and how much from your own `npm install`s.
        progress?(L("disk.stage.caches"))
        let caches: [(String, String, String?)] = [
            ("\(home)/.npm/_cacache", L("disk.name.npm"), "npm cache verify"),
            ("\(home)/Library/pnpm/store", L("disk.name.pnpm"), "pnpm store prune"),
            ("\(home)/.cache", "~/.cache", nil),
        ]
        let cacheSizes = FileMeasure.sizes(caches.map(\.0))
        for (path, name, cmd) in caches {
            guard let bytes = cacheSizes[path], bytes > 0 else { continue }
            report.items.append(DiskItem(
                path: path, displayName: name, bytes: bytes,
                category: .packageCache, confidenceRaw: Confidence.inferred.rawValue,
                safeToDelete: cmd != nil,
                note: L("disk.note.cache"),
                suggestedCommand: cmd))
        }

        // 4. node_modules — distinguishing whether the repo has traces of an agent.
        progress?(L("disk.stage.modules"))
        report.items.append(contentsOf: scanNodeModules(home: home))

        // How much of each item can realistically be deleted — computed HERE, once, in the background,
        // and not on every view refresh. For everything except scratchpads
        // this is a free copy of `bytes`; only they descend into `du`.
        progress?(L("disk.stage.deletable"))
        for i in report.items.indices {
            report.items[i].deletableBytes = DiskActions.deletableBytes(report.items[i])
        }

        report.durationSeconds = Date().timeIntervalSince(started)
        report.scannedAt = Date()
        report.items.sort { $0.bytes > $1.bytes }
        return report
    }

    /// A "copy-me" command next to an item — ONLY when it can be written
    /// honestly on one line.
    ///
    /// For the scratchpads directory it can't. The button in the UI deletes only
    /// sessions untouched for a day (`DiskActions.staleAfter`, computed over the whole subtree);
    /// `rm -rf …/*` next to it would delete EVERYTHING, including sessions in progress.
    /// Two adjacent elements of one row did two different things, and the more dangerous
    /// one looked like a shortcut for the safe one. There is no one-liner that
    /// reproduces that rule, so instead of an approximation there is nothing here.
    static func suggestedCleanup(path: String, safe: Bool) -> String? {
        guard safe, !DiskActions.isScratchpadRoot(path) else { return nil }
        return "rm -rf \(DiskActions.shellQuoted(path))/*"
    }

    // MARK: - DerivedData

    private static func scanDerivedData(home: String) -> [DiskItem] {
        let root = "\(home)/Library/Developer/Xcode/DerivedData"
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: root) else { return [] }

        // All subdirectories measured in parallel — `du` waits on the disk, not on the CPU,
        // so this is an order-of-magnitude difference, not a cosmetic one.
        let dirs = entries.compactMap { entry -> String? in
            let dir = "\(root)/\(entry)"
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { return nil }
            return dir
        }
        let sizes = FileMeasure.sizes(dirs)

        var items: [DiskItem] = []
        for dir in dirs {
            let entry = (dir as NSString).lastPathComponent
            guard let bytes = sizes[dir], bytes > 1_048_576 else { continue }

            let workspace = FileMeasure.workspacePath(plist: "\(dir)/info.plist")
            let projectGone = workspace.map { !fm.fileExists(atPath: $0) } ?? false
            let fromAgent = workspace.map { path in
                agentPathMarkers.contains { path.contains($0) }
            } ?? false

            if projectGone {
                // The disk equivalent of PPID == 1: the artifact outlived its project.
                items.append(DiskItem(
                    path: dir, displayName: entry.split(separator: "-").first.map(String.init) ?? entry,
                    bytes: bytes, category: .deadArtifact,
                    confidenceRaw: (fromAgent ? Confidence.traced : .inferred).rawValue,
                    safeToDelete: true,
                    note: fromAgent
                        ? L("disk.note.deadagent", shorten(workspace ?? "", home))
                        : L("disk.note.dead", shorten(workspace ?? "", home)),
                    suggestedCommand: "rm -rf \(DiskActions.shellQuoted(dir))"))
            } else if fromAgent {
                items.append(DiskItem(
                    path: dir, displayName: entry.split(separator: "-").first.map(String.init) ?? entry,
                    bytes: bytes, category: .buildCache,
                    confidenceRaw: Confidence.traced.rawValue,
                    safeToDelete: false,
                    note: L("disk.note.agentbuild"),
                    suggestedCommand: nil))
            }
        }
        return items
    }


    // MARK: - node_modules

    private static func scanNodeModules(home: String) -> [DiskItem] {
        let fm = FileManager.default
        let roots = ["\(home)/Documents/Repos", "\(home)/Desktop", home]
        var seen = Set<String>()
        var items: [DiskItem] = []

        // First just the list of candidates (a cheap existence check),
        // then one parallel measurement of all of them at once.
        var candidates: [(nm: String, project: String, candidate: String)] = []
        for root in roots {
            guard let entries = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for entry in entries {
                let project = "\(root)/\(entry)"
                for candidate in [project, "\(project)/apps/mobile", "\(project)/apps/web"] {
                    let nm = "\(candidate)/node_modules"
                    guard !seen.contains(nm), fm.fileExists(atPath: nm) else { continue }
                    seen.insert(nm)
                    candidates.append((nm, project, candidate))
                }
            }
        }
        let moduleSizes = FileMeasure.sizes(candidates.map(\.nm))

        for (nm, project, candidate) in candidates {
            do {
                    guard let bytes = moduleSizes[nm], bytes > 50_000_000 else { continue }
                    let hasAgentTraces = agentProjectMarkers.contains {
                        fm.fileExists(atPath: "\(project)/\($0)")
                    }
                    items.append(DiskItem(
                        path: nm, displayName: shorten(candidate, home) + "/node_modules", bytes: bytes,
                        category: .nodeModules,
                        confidenceRaw: (hasAgentTraces ? Confidence.inferred : .inferred).rawValue,
                        safeToDelete: false,
                        note: hasAgentTraces
                            ? L("disk.note.nodemodules.agent")
                            : L("disk.note.nodemodules"),
                        suggestedCommand: nil))
            }
        }
        return items
    }

    // MARK: - measurement

    private static func shorten(_ path: String, _ home: String) -> String {
        let p = path.replacingOccurrences(of: home, with: "~")
        return p.count > 60 ? "…" + String(p.suffix(58)) : p
    }
}
