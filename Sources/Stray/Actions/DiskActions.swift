import Foundation

enum DiskActionError: LocalizedError {
    case notDeletable(String)
    case outsideSandbox(String)
    case symlink(String)
    case vanished(String)
    case projectCameBack(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notDeletable(let p):    return L("disk.err.notdeletable", p)
        case .outsideSandbox(let p):  return L("disk.err.outsidesandbox", p)
        case .symlink(let p):         return L("disk.err.symlink", p)
        case .vanished(let p):        return L("disk.err.vanished", p)
        case .projectCameBack(let p): return L("disk.err.projectcameback", p)
        case .failed(let p):          return L("disk.err.failed", p)
        }
    }
}

/// Deleting from disk.
///
/// The most dangerous module in the project: a `kill` can be undone by restarting the
/// process, while a deleted directory cannot be undone by anything. Hence the four barriers
/// every item must pass, and the Trash instead of `rm` as the default route.
enum DiskActions {

    /// How long a directory must go unmodified before a session directory counts as abandoned.
    ///
    /// This is not precaution for its own sake: when this code was written, the scratchpad
    /// directory held a session directory last modified 37 minutes earlier — i.e. a LIVE one.
    /// Without this threshold, "clean up scratchpads" would have pulled the working directory
    /// out from under active work.
    static let staleAfter: TimeInterval = 24 * 3600

    // MARK: - barrier 1: path sandbox

    /// Normalizes a path to a single form.
    ///
    /// `standardizingPath` turns `/private/tmp/...` into `/tmp/...`, but only for paths
    /// that exist — and `resolvingSymlinksInPath` has the same asymmetry. The root prefix
    /// does not exist as a file, so both functions left it in a different form than the
    /// item's path, and the sandbox rejected a directory it had itself declared safe.
    ///
    /// So we reduce `/private/tmp` and `/private/var` to the short form ourselves,
    /// deterministically and without asking the filesystem anything.
    static func normalize(_ path: String) -> String {
        var p = (path as NSString).standardizingPath
        for prefix in ["/private/tmp/", "/private/var/", "/private/tmp", "/private/var"]
        where p.hasPrefix(prefix) {
            p = String(p.dropFirst("/private".count))
            break
        }
        return p
    }

    private static var allowedRoots: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            "\(home)/Library/Developer/Xcode/DerivedData/",
            "\(home)/.claude/",
            "\(home)/.codex/",
            "\(home)/.npm/",
            "\(home)/Library/pnpm/",
            "\(home)/.cache/",
            FileMeasure.scratchpadPrefix,
        ].map(normalize)
    }

    /// All barriers at once. Called right before deletion, not at scan time —
    /// the report can be several minutes old and the world may have changed in the meantime.
    static func validate(_ item: DiskItem) throws {
        let fm = FileManager.default
        let path = normalize(item.path)

        // 1. only what the scanner itself marked as safe
        guard item.safeToDelete else { throw DiskActionError.notDeletable(item.displayName) }

        // 2. only inside known directories — no paths from outside
        guard allowedRoots.contains(where: { path.hasPrefix($0) }) else {
            throw DiskActionError.outsideSandbox(item.displayName)
        }

        // 3. never through a symlink — otherwise we delete the target, not the link
        let attrs = try? fm.attributesOfItem(atPath: path)
        if let type = attrs?[.type] as? FileAttributeType, type == .typeSymbolicLink {
            throw DiskActionError.symlink(item.displayName)
        }
        guard fm.fileExists(atPath: path) else { throw DiskActionError.vanished(item.displayName) }

        // 4. a dead artifact must still be dead — the project may have come back
        //    (unmounted disk, restored repo, switched worktree)
        if item.category == .deadArtifact {
            if let workspace = FileMeasure.workspacePath(plist: "\(path)/info.plist"),
               fm.fileExists(atPath: workspace) {
                throw DiskActionError.projectCameBack(item.displayName)
            }
        }
    }

    // MARK: - deletion

    /// To the Trash. The default route, because it is reversible with one click.
    /// On the same volume it is a plain rename, so it is instant even for 12 GB.
    @discardableResult
    static func trash(_ item: DiskItem) throws -> UInt64 {
        try validate(item)
        return try remove(item) { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    /// Irreversibly. To be chosen only deliberately — the space comes back immediately,
    /// without waiting for the Trash to be emptied.
    @discardableResult
    static func deletePermanently(_ item: DiskItem) throws -> UInt64 {
        try validate(item)
        return try remove(item) { url in
            try FileManager.default.removeItem(at: url)
        }
    }

    /// The path shared by both modes. The scratchpad directory is treated separately:
    /// we delete only those subdirectories nobody has touched in a day.
    private static func remove(_ item: DiskItem,
                               using operation: (URL) throws -> Void) throws -> UInt64 {
        if isScratchpadRoot(item.path) {
            return try removeStaleChildren(of: item.path, using: operation)
        }
        let url = URL(fileURLWithPath: item.path)
        do { try operation(url) } catch { throw DiskActionError.failed(item.displayName) }
        return item.bytes
    }

    static func isScratchpadRoot(_ path: String) -> Bool {
        let normalized = normalize(path)
        let prefix = normalize(FileMeasure.scratchpadPrefix)
        guard normalized.hasPrefix(prefix) else { return false }
        return !normalized.dropFirst(prefix.count).contains("/")
    }

    /// Returns the bytes actually freed — not the ones the report promised.
    private static func removeStaleChildren(of root: String,
                                            using operation: (URL) throws -> Void) throws -> UInt64 {
        let fm = FileManager.default
        var freed: UInt64 = 0
        for child in (try? fm.contentsOfDirectory(atPath: root)) ?? [] {
            let path = "\(root)/\(child)"
            guard childIsSafe(path) else { continue }
            guard isStale(path) else { continue }   // an active session is left untouched
            let size = (FileMeasure.size(path) ?? 0)
            do {
                try operation(URL(fileURLWithPath: path))
                freed += size
            } catch { continue }                    // one stubborn item does not abort the rest
        }
        return freed
    }

    /// Whether a directory is abandoned — computed from the NEWEST mtime in the whole subtree.
    ///
    /// The top-level directory's mtime alone is not enough, and this is no subtlety:
    /// on macOS a write deep down (`session/subdir/file`) does NOT bump the mtime of the
    /// parent directory. Measured — a directory containing a file written a second ago can
    /// still have an mtime from a year ago:
    ///
    ///     2025-01-01 00:00:00  session
    ///     2026-08-27 13:19:26  session/deep/deeper/file.txt
    ///
    /// A session working in a subdirectory of its own scratchpad was therefore classified
    /// as abandoned and deleted from under running work — exactly the outcome `staleAfter`
    /// was meant to prevent. A single `mkdir` was enough to get around it.
    ///
    /// The walk stops at the FIRST fresh entry, so it is cheap for a live session;
    /// we pay for the full traversal only for a directory that is about to disappear anyway.
    static func isStale(_ path: String, now: Date = Date()) -> Bool {
        let cutoff = now.addingTimeInterval(-staleAfter)
        // No readable mtime = no permission to delete. The default answer is the conservative one.
        guard let own = modificationDate(path), own < cutoff else { return false }

        let fm = FileManager.default
        guard let walker = fm.enumerator(at: URL(fileURLWithPath: path),
                                         includingPropertiesForKeys: [.contentModificationDateKey],
                                         options: []) else { return true }
        for case let url as URL in walker {
            guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate else { continue }
            if modified >= cutoff { return false }
        }
        return true
    }

    /// `attributesOfItem` does not follow symlinks, so for a link we get its own
    /// mtime — not the mtime of the target, which may live somewhere else entirely.
    private static func modificationDate(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    /// How much of an item can actually be deleted — for scratchpads that is only a part.
    ///
    /// The filters MUST be the same as in `removeStaleChildren`. If they drifted apart,
    /// the app would promise a number on the button that it cannot deliver.
    static func deletableBytes(_ item: DiskItem) -> UInt64 {
        guard isScratchpadRoot(item.path) else { return item.bytes }
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: item.path)) ?? [])
            .map { "\(item.path)/\($0)" }
            .filter { childIsSafe($0) && isStale($0) }
            .reduce(UInt64(0)) { $0 + (FileMeasure.size($1) ?? 0) }
    }

    // MARK: - helpers

    /// Barriers 2 and 3 for a SINGLE child of the scratchpad directory.
    ///
    /// `validate` applies to items from the report. The children do not exist at scan
    /// time — they come into being only here, right before deletion — so they bypassed
    /// all four barriers. "Four barriers" meant something different on each of the two
    /// deletion paths, and that is a difference nobody would have noticed:
    /// both look the same from the outside.
    ///
    /// The `/tmp` directory is world-writable (sticky bit), so the scratchpad root
    /// can be planted before the real one is created.
    static func childIsSafe(_ path: String) -> Bool {
        let normalized = normalize(path)
        guard allowedRoots.contains(where: { normalized.hasPrefix($0) }) else { return false }
        guard let type = (try? FileManager.default.attributesOfItem(atPath: normalized))?[.type]
                as? FileAttributeType else { return false }
        return type != .typeSymbolicLink
    }

    /// A path inserted into a shell command — to be COPIED by a human,
    /// never executed by the program.
    ///
    /// The sibling line for DerivedData quoted; the one for agent directories did not —
    /// and an unquoted `rm -rf /Users/Jan Kowalski/.claude/image-cache/*` deletes
    /// `/Users/Jan`. A single quote disables EVERYTHING in the shell: spaces, `$`,
    /// the backtick, the backslash. The only thing you cannot write inside it is
    /// itself, hence the classic close-escape-reopen.
    static func shellQuoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
