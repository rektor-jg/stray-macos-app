import XCTest
@testable import Stray

/// Regression tests after the security review of 18.08.2026.
/// Every finding gets its own test here so it cannot come back unnoticed.
final class SecurityTests: XCTestCase {

    /// Realistic command lines containing secrets. The values are made up,
    /// but their shape matches real tokens.
    private let leaky = [
        "node deploy.js --token=ghp_AbCdEf1234567890XyZ --env prod",
        "npx wrangler deploy --api-key sk-ant-api03-NOTAREALSECRETVALUE99",
        "python train.py --hf-token hf_QwErTyUiOpAsDfGhJkL",
        "curl -H 'Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9'",
        "aws s3 sync . s3://bucket --profile AKIAIOSFODNN7EXAMPLE",
        "node index.js --password hunter2secretvalue --port 3000",
        "API_KEY=sk_live_51H8xQwErTyUiOpAsDf node server.js",
        "npm publish --token npm_aBcDeFgHiJkLmNoPqRsTuVwXyZ012345",
        "deploy --access-token glpat-XyZaBcDeFgHiJkLmNoPq",
    ]

    /// Fragments that must NOT survive masking.
    private let mustNotSurvive = [
        "AbCdEf1234567890XyZ", "NOTAREALSECRETVALUE99", "QwErTyUiOpAsDfGhJkL",
        "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9", "IOSFODNN7EXAMPLE",
        "hunter2secretvalue", "51H8xQwErTyUiOpAsDf",
        "aBcDeFgHiJkLmNoPqRsTuVwXyZ012345", "XyZaBcDeFgHiJkLmNoPq",
    ]

    func testMaskerRemovesEveryKnownSecretShape() {
        for command in leaky {
            let masked = SecretMasker.mask(command)
            for secret in mustNotSurvive where command.contains(secret) {
                XCTAssertFalse(masked.contains(secret),
                               "secret survived masking in: \(command)\n  → \(masked)")
            }
        }
    }

    func testMaskerKeepsCommandReadable() {
        let masked = SecretMasker.mask("node deploy.js --token=ghp_AbCdEf1234567890XyZ --env prod")
        XCTAssertTrue(masked.contains("node deploy.js"), "the command name must stay readable")
        XCTAssertTrue(masked.contains("--env prod"), "the remaining arguments must stay readable")
    }

    /// FINDING: "Ignore this process" saved the first four tokens of the command
    /// to UserDefaults WITHOUT masking. That is a plist file on disk, which outlives the app
    /// and which the user never looks at — the secret stayed there forever.
    func testIgnoreListNeverPersistsSecrets() {
        let key = "stray.ignoredCommands"
        let backup = UserDefaults.standard.stringArray(forKey: key)
        defer { UserDefaults.standard.set(backup, forKey: key); IgnoreList.invalidate() }
        UserDefaults.standard.removeObject(forKey: key)
        IgnoreList.invalidate()   // a write that bypasses add() does not invalidate it on its own

        for command in leaky { IgnoreList.add(command) }

        let persisted = (UserDefaults.standard.stringArray(forKey: key) ?? []).joined(separator: " ")
        for secret in mustNotSurvive {
            XCTAssertFalse(persisted.contains(secret),
                           "secret written to disk in UserDefaults: \(secret)")
        }
    }

    func testIgnoreStillMatchesAfterTokenRotation() {
        let key = "stray.ignoredCommands"
        let backup = UserDefaults.standard.stringArray(forKey: key)
        defer { UserDefaults.standard.set(backup, forKey: key); IgnoreList.invalidate() }
        UserDefaults.standard.removeObject(forKey: key)
        IgnoreList.invalidate()   // a write that bypasses add() does not invalidate it on its own

        // Masking reduces the token to a constant, so key rotation does not lose the user's choice.
        IgnoreList.add("node deploy.js --token=ghp_AAAAAAAAAAAAAAAAAAAA --env prod")
        XCTAssertTrue(
            IgnoreList.contains("node deploy.js --token=ghp_BBBBBBBBBBBBBBBBBBBB --env prod"),
            "ignoring must survive token rotation")
    }

    /// Masking must be linear — a tool that exists because of catastrophic backtracking
    /// must not hang on it itself.
    func testMaskerStaysLinearOnHostileInput() {
        for hostile in [String(repeating: "sk-", count: 50_000),
                        String(repeating: "Bearer ", count: 20_000),
                        String(repeating: "--token=", count: 20_000)] {
            let started = Date()
            _ = SecretMasker.mask(hostile)
            XCTAssertLessThan(Date().timeIntervalSince(started), 2.0,
                              "masking must be linear")
        }
    }

    /// FINDING: the deletion sandbox must reject upward traversal.
    func testDeletionSandboxRejectsTraversal() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for hostile in [
            "\(home)/.claude/../../../etc/passwd",
            "\(home)/.claude/../.ssh",
            "\(home)/.npm/../../../../System/Library",
            "\(home)/.cache/../../../../private/var/db",
            "/etc/passwd", "/", "/System",
        ] {
            let item = DiskItem(path: hostile, displayName: "hostile", bytes: 1,
                                category: .agentData,
                                confidenceRaw: Confidence.measured.rawValue,
                                safeToDelete: true, note: "", suggestedCommand: nil)
            XCTAssertThrowsError(try DiskActions.validate(item),
                                 "the sandbox must reject: \(hostile)")
        }
    }

    /// FINDING: between the scan and the click on "Kill" the process could have died,
    /// and the kernel could have handed the same PID to something else.
    func testKillGuardRejectsMismatchedStartTime() {
        let me = getpid()
        XCTAssertFalse(
            ProcessActions.startMatches(pid: me, expected: Date(timeIntervalSince1970: 0)),
            "different start time = different process, it must not be touched")
        XCTAssertEqual(ProcessActions.terminateTree(pid: me,
                                                    expectedStart: Date(timeIntervalSince1970: 0)),
                       0, "the guard must stop the kill before it does anything")
    }

    func testKillGuardAcceptsMatchingStartTime() {
        let me = getpid()
        guard let (_, _, _, _, started) = ProcScanner.sample(me, at: Date()) else {
            return XCTFail("cannot read our own process")
        }
        XCTAssertTrue(ProcessActions.startMatches(pid: me, expected: started))
    }

    /// FINDING: the PID-recycling guard worked ONLY on the root of the tree and ONLY once,
    /// on entry. Descendants were not checked at all, and SIGKILL went out 5 s after SIGTERM
    /// without re-checking — that is, to a number that might already belong to someone else.
    /// Killing a subtree takes up to 5 s per process, so this window is real, not theoretical.
    func testEveryTargetCarriesItsStartTime() {
        let targets = ProcessActions.subtree(of: getpid())
        XCTAssertFalse(targets.isEmpty, "our own process must be in its own subtree")
        guard let (_, _, _, _, started) = ProcScanner.sample(getpid(), at: Date()) else {
            return XCTFail("cannot read our own process")
        }
        guard let me = targets.first(where: { $0.pid == getpid() }) else {
            return XCTFail("the root must be on the target list")
        }
        XCTAssertEqual(me.startedAt.timeIntervalSince1970, started.timeIntervalSince1970,
                       accuracy: 1.0,
                       "every target must carry its start time — a bare number is not an address")
    }

    /// No signal may go out if the start time does not match — also for
    /// a single process, not only through `terminateTree`.
    func testTerminateRefusesMismatchedStartTime() {
        XCTAssertFalse(
            ProcessActions.terminate(pid: getpid(),
                                     expectedStart: Date(timeIntervalSince1970: 0),
                                     graceSeconds: 0.1),
            "a mismatched start time must stop the signal before it is sent")
    }

    /// Proof that despite all this caution, killing STILL KILLS — and the whole tree at that.
    ///
    /// The test builds a real subtree (`sh` → `sleep`), so it touches the kernel, not a mock.
    /// It is safe: the processes are our own, freshly created, and nothing besides the test knows them.
    func testTerminateTreeKillsRootAndChild() throws {
        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = ["-c", "/bin/sleep 30 & /bin/sleep 30"]
        try sh.run()
        let root = sh.processIdentifier
        defer { if ProcessActions.isAlive(root) { kill(root, SIGKILL) } }

        // a moment for the child to get spawned
        Thread.sleep(forTimeInterval: 0.5)

        guard let (_, _, _, _, started) = ProcScanner.sample(root, at: Date()) else {
            return XCTFail("cannot read the freshly started process")
        }
        XCTAssertGreaterThanOrEqual(ProcessActions.subtree(of: root).count, 2,
                                    "the subtree must include the shell and its child")

        let killed = ProcessActions.terminateTree(pid: root, expectedStart: started,
                                                  graceSeconds: 2.0)
        XCTAssertGreaterThanOrEqual(killed, 2, "the whole tree must be killed, not just the root")
        XCTAssertFalse(ProcessActions.isAlive(root), "the root must be gone")
    }

    /// FINDING: agent name matching went by prefix, so the Apple system service
    /// `CursorUIViewService` (it belongs to the text cursor, not the Cursor editor)
    /// was counted as an AI process and inflated the footprint.
    func testAgentMatchingRejectsSystemServices() {
        XCTAssertFalse(AgentSignatures.isAgent("CursorUIViewService"),
                       "an Apple system service is not an AI agent")
        XCTAssertFalse(AgentSignatures.isAgent(
            name: "CursorUIViewService",
            command: "/System/Library/PrivateFrameworks/TextInputUIMacHelper.framework/"
                   + "Versions/A/XPCServices/CursorUIViewService.xpc/Contents/MacOS/CursorUIViewService"))
        // anything under /System/ is rejected regardless of name
        XCTAssertFalse(AgentSignatures.isAgent(name: "claude",
                                               command: "/System/Library/CoreServices/claude"))
    }

    func testAgentMatchingStillCatchesRealAgents() {
        for name in ["claude", "claude.exe", "Claude", "codex", "cursor", "aider"] {
            XCTAssertTrue(AgentSignatures.isAgent(name), "\(name) must be recognized")
        }
        XCTAssertTrue(AgentSignatures.isAgent("Claude Helper (Renderer)"),
                      "helper processes of the desktop app count too")
        XCTAssertTrue(AgentSignatures.isAgent(
            name: "claude.exe",
            command: "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe"))
    }

    /// Reading someone else's environment means walking past live secrets —
    /// right next to the agent markers sits CLAUDE_CODE_MESSAGING_TOKEN.
    /// The parser may take named keys only.
    func testEnvironmentReaderTakesOnlyNamedKeys() {
        // Read the environment of the test process ITSELF: it is full of variables,
        // but no secret value may end up in the resulting structure.
        let info = ProcScanner.processInfo(getpid())
        let mirror = String(describing: info.agent as Any)
        for forbidden in ["TOKEN", "SECRET", "PASSWORD", "cc-socks"] {
            XCTAssertFalse(mirror.contains(forbidden),
                           "secret value leaked into AgentEnv: \(forbidden)")
        }
    }

    /// "13 agents" mixed CLI sessions with the desktop app and bridges.
    func testAgentKindSeparatesSessionsFromDesktopApp() {
        XCTAssertEqual(AgentSignatures.kind(name: "claude", command: "/opt/homebrew/bin/claude",
                                            tty: "ttys000"), .cliSession)
        XCTAssertEqual(AgentSignatures.kind(name: "Claude Helper (Renderer)",
                                            command: "/Applications/Claude.app/Contents/Frameworks/Claude Helper (Renderer).app/Contents/MacOS/Claude Helper (Renderer)",
                                            tty: nil), .desktopApp)
        XCTAssertEqual(AgentSignatures.kind(name: "claude.exe",
                                            command: "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe",
                                            tty: nil), .helper,
                       "an agent without a terminal is a bridge/infrastructure, not a session")
        XCTAssertNil(AgentSignatures.kind(name: "node", command: "/usr/local/bin/node", tty: "ttys000"))
    }

    /// The app must not reach out to the network — it reads other people's command lines,
    /// so every connection would be a leak channel.
    /// Up to version 0.2.0 this test verified that the binary LINKS NO network
    /// symbols AT ALL. The update check changed that guarantee, so it had to be
    /// replaced — but not by a mere declaration in the README.
    ///
    /// What remains is narrower and still hard: the only way out to the network may be URLSession,
    /// i.e. a path that can be inspected in a single file and checked by the test below.
    /// BSD sockets in this binary would mean a channel of its own that cannot be audited — and Stray
    /// reads the environment variables of other people's processes and walks past live tokens.
    func testNoHandRolledSocketsLinked() throws {
        // The path must NOT be hard-coded. It used to be: `.build/debug/StrayPackageTests.xctest`,
        // but Swift Build (toolchain 6.4) names the bundle `StrayTests.xctest` and puts it
        // elsewhere — the test silently turned into "skipped" on every run.
        // The test bundle contains the Stray module code, so the binary we are currently
        // running in is enough; if the app itself sits next to it, we check it as well.
        let testBinary = try XCTUnwrap(Bundle(for: SecurityTests.self).executablePath,
                                       "test bundle without a binary")
        let products = Bundle(for: SecurityTests.self).bundleURL.deletingLastPathComponent()
        let app = products.appendingPathComponent("Stray").path
        let binaries = [testBinary] + (FileManager.default.isExecutableFile(atPath: app) ? [app] : [])

        for binary in binaries {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/nm")
            task.arguments = ["-u", binary]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            try task.run()
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            task.waitUntilExit()
            XCTAssertTrue(out.contains("_proc_pid"), "nm does not see Stray code in \(binary)")
            for forbidden in ["_socket", "_connect", "_bind", "_listen", "_sendto", "_recvfrom"] {
                XCTAssertFalse(out.contains("\n\(forbidden)\n") || out.hasSuffix(forbidden),
                               "hand-rolled socket in \(binary): \(forbidden)")
            }
        }
    }

    /// A fresh install must not reach out to the network on its own.
    func testUpdateCheckIsOffByDefault() throws {
        let suite = "stray.tests.updates"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(defaults.bool(forKey: UpdateChecker.enabledKey),
                       "a missing entry must mean: disabled")
    }

    /// Exactly what leaves this binary for the network — inspected without touching the network.
    func testUpdateRequestCarriesNothingAboutTheMachine() throws {
        let r = UpdateChecker.request()
        let url = try XCTUnwrap(r.url)

        XCTAssertEqual(url, UpdateChecker.endpoint, "the address is pinned, not configurable")
        XCTAssertEqual(url.scheme, "https")
        XCTAssertNil(URLComponents(url: url, resolvingAgainstBaseURL: false)?.query,
                     "no query parameters")
        XCTAssertEqual(r.httpMethod, "GET")
        XCTAssertNil(r.httpBody, "GET without a body — nothing to send about the machine")
        XCTAssertNil(r.httpBodyStream)

        let headers = r.allHTTPHeaderFields ?? [:]
        XCTAssertEqual(Set(headers.keys), ["Accept", "User-Agent"],
                       "no additional headers")
        XCTAssertEqual(headers["User-Agent"], "Stray",
                       "User-Agent without the app version and without the OS version")
        XCTAssertFalse(headers.values.contains { $0.contains(UpdateChecker.currentVersion) },
                       "the app version does not leave in the headers")
    }

    /// "0.10.0" is newer than "0.9.0". A lexicographic comparison would claim otherwise
    /// and after the tenth release the badge would go silent forever.
    func testVersionComparisonIsNumericNotLexicographic() {
        XCTAssertTrue(UpdateChecker.isNewer("0.10.0", than: "0.9.0"))
        XCTAssertFalse(UpdateChecker.isNewer("0.9.0", than: "0.10.0"))
        XCTAssertTrue(UpdateChecker.isNewer("v1.0.0", than: "0.9.9"))
        XCTAssertFalse(UpdateChecker.isNewer("0.2.0", than: "0.2.0"), "the same version is not an update")
        XCTAssertFalse(UpdateChecker.isNewer("0.1.0", than: "0.2.0"))
        XCTAssertTrue(UpdateChecker.isNewer("0.3.0-beta1", than: "0.2.0"))
    }

    // MARK: - review of 27.08.2026

    /// FINDING: `html_url` from the GitHub response went straight into `URL(string:)`,
    /// and from there into a `Link` in the footer — that is, into `NSWorkspace.open`. `URL(string:)`
    /// is not validation: it lets through `file://` and every scheme registered by
    /// any installed app. Clicking the "new version available" badge
    /// could launch a program instead of opening a web page.
    func testUpdateURLRejectsEverythingButGitHubOverHTTPS() {
        for hostile in [
            "file:///Applications/Calculator.app",
            "file:///tmp/evil.sh",
            "vscode://file/etc/passwd",
            "javascript:alert(1)",
            "http://github.com/x/y",                    // no TLS
            "https://github.com.evil.test/x/y",         // appended-suffix trick
            "https://evil.test/github.com/x/y",
            "https://raw.githubusercontent.com/x/y",    // another GitHub host is still not github.com
            "",
        ] {
            XCTAssertNil(UpdateChecker.releaseURL(hostile),
                         "an address from the network must be rejected: \(hostile)")
        }
    }

    func testUpdateURLStillAcceptsRealReleasePages() throws {
        let real = "https://github.com/rektor-jg/stray-macos-app/releases/tag/v0.4.0"
        XCTAssertEqual(UpdateChecker.releaseURL(real)?.absoluteString, real)
        for good in ["https://www.github.com/x/y", "https://a.b.github.com/x",
                     "https://user@github.com/x/y",
                     // Scheme and host are case-insensitive (RFC 3986).
                     // Rejecting them is not dangerous, but silently disables the whole feature.
                     "HTTPS://github.com/x/y", "https://GitHub.com/x/y"] {
            XCTAssertNotNil(UpdateChecker.releaseURL(good), "a valid address was rejected: \(good)")
        }
    }

    /// A string suffix is not the same thing as a domain-name suffix.
    /// `hasSuffix(".github.com")` lets through the host `.github.com` — with an empty label.
    func testUpdateURLComparesDomainLabelsNotStringSuffix() {
        for hostile in ["https://.github.com/x", "https://..github.com/x",
                       "https://github.com./x", "https://evil.test/github.com",
                       "https://notgithub.com/x", "https://xn--github-3va.com/x"] {
            XCTAssertNil(UpdateChecker.releaseURL(hostile), "must reject: \(hostile)")
        }
    }

    /// The version label also comes from the network and also ends up in the UI.
    func testUpdateTagFromNetworkIsShapedLikeAVersion() {
        for hostile in ["", String(repeating: "9", count: 33), "1.0/../..",
                        "1.0 <script>", "v1.0\n\nUPDATE AVAILABLE"] {
            XCTAssertNil(UpdateChecker.sanitizedTag(hostile),
                         "a label from the network must be rejected: \(hostile)")
        }
        for good in ["v0.4.0", "0.4.0", "0.4.0-beta1", "1.0.0-rc.2"] {
            XCTAssertEqual(UpdateChecker.sanitizedTag(good), good)
        }
    }

    /// FINDING: the command copied to the clipboard inserted the path without quotes.
    /// The twin row for DerivedData quoted it, the one for agent directories did not —
    /// and `rm -rf /Users/Jan Kowalski/.claude/image-cache/*` deletes `/Users/Jan`.
    ///
    /// The test does not inspect the string; it RUNS it in a shell on real directories:
    /// only execution proves that the quoting works.
    func testSuggestedCommandDeletesOnlyItsOwnDirectory() throws {
        let base = try makeSandbox()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let fm = FileManager.default

        // A name with every character that means something in a shell.
        let nasty = "\(base)/my dir 'with' $quote `and` backtick"
        let bystander = "\(base)/Jan"                     // what missing quotes would eat
        try fm.createDirectory(atPath: "\(nasty)/payload", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: bystander, withIntermediateDirectories: true)
        try "do not touch".write(toFile: "\(bystander)/important.txt", atomically: true, encoding: .utf8)

        let cmd = try XCTUnwrap(DiskScanner.suggestedCleanup(path: nasty, safe: true))
        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = ["-c", cmd]
        sh.standardError = FileHandle.nullDevice
        try sh.run()
        sh.waitUntilExit()

        XCTAssertFalse(fm.fileExists(atPath: "\(nasty)/payload"),
                       "the command must clean up its own directory")
        XCTAssertTrue(fm.fileExists(atPath: "\(bystander)/important.txt"),
                      "the bystander directory must survive — quoting is the only protection here")
    }

    /// FINDING: next to a button that deletes ONLY sessions untouched for a day,
    /// sat an `rm -rf …/*` command that deletes everything, running sessions included.
    /// Two adjacent things in one row did different things, and the more dangerous one
    /// looked like a shortcut to the safe one.
    func testNoOneLinerOfferedForScratchpadRoot() {
        XCTAssertTrue(DiskActions.isScratchpadRoot(FileMeasure.scratchpadRoot))
        XCTAssertNil(DiskScanner.suggestedCleanup(path: FileMeasure.scratchpadRoot, safe: true),
                     "there is no one-liner that reproduces the freshness rule — so there is none at all")
        XCTAssertNil(DiskScanner.suggestedCleanup(path: "/tmp/anything", safe: false),
                     "a non-deletable item does not get a deleting command")
    }

    /// FINDING: `isStale` read the mtime of the top-level directory ONLY, and on macOS
    /// a write deep inside does not bump the parent directory's mtime. A session working
    /// in a subdirectory of its scratchpad was classified as abandoned
    /// and deleted from under running work. A single `mkdir` was enough to bypass
    /// the only guard this path has.
    func testStaleCheckSeesWritesDeepInTheTree() throws {
        let base = try makeSandbox()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let fm = FileManager.default

        let session = "\(base)/sesja"
        try fm.createDirectory(atPath: "\(session)/deep/deeper", withIntermediateDirectories: true)
        try "active work".write(toFile: "\(session)/deep/deeper/file.txt",
                                  atomically: true, encoding: .utf8)
        // Top-level directory set back by a year — exactly what the system does
        // when a session works only in a subdirectory.
        let longAgo = Date(timeIntervalSinceNow: -365 * 24 * 3600)
        try fm.setAttributes([.modificationDate: longAgo], ofItemAtPath: session)

        XCTAssertEqual(
            (try fm.attributesOfItem(atPath: session)[.modificationDate] as? Date)?
                .timeIntervalSince1970 ?? 0,
            longAgo.timeIntervalSince1970, accuracy: 2.0,
            "test precondition: the top-level directory mtime MUST be old")
        XCTAssertFalse(DiskActions.isStale(session),
                       "a fresh file deep inside means the session is alive — the directory is untouchable")
    }

    /// Despite all this caution, a truly abandoned directory must STILL be deleted.
    func testStaleCheckStillCatchesAbandonedSession() throws {
        let base = try makeSandbox()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let fm = FileManager.default

        let session = "\(base)/abandoned"
        try fm.createDirectory(atPath: "\(session)/deep", withIntermediateDirectories: true)
        try "old".write(toFile: "\(session)/deep/file.txt", atomically: true, encoding: .utf8)

        let longAgo = Date(timeIntervalSinceNow: -365 * 24 * 3600)
        for path in ["\(session)/deep/file.txt", "\(session)/deep", session] {
            try fm.setAttributes([.modificationDate: longAgo], ofItemAtPath: path)
        }
        XCTAssertTrue(DiskActions.isStale(session),
                      "nothing here has been alive for a year — this is exactly what should disappear")
    }

    /// FINDING: deleting the children of the scratchpad directory bypassed `validate`.
    /// The children do not exist at scan time, so they walked past all four
    /// guards — "four guards" meant something different on each of the two deletion paths.
    func testScratchpadChildrenGetTheSameBarriers() throws {
        let base = try makeSandbox()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let fm = FileManager.default

        let real = "\(base)/real"
        try fm.createDirectory(atPath: real, withIntermediateDirectories: true)
        XCTAssertTrue(DiskActions.childIsSafe(real), "a regular directory inside the sandbox passes")

        // A symlink pointing outside the sandbox — `/tmp` is writable by everyone,
        // so the scratchpad root can be substituted.
        let link = "\(base)/symlink"
        try fm.createSymbolicLink(atPath: link, withDestinationPath: NSHomeDirectory())
        XCTAssertFalse(DiskActions.childIsSafe(link), "we never touch symlinks")

        XCTAssertFalse(DiskActions.childIsSafe("/etc/passwd"), "outside the sandbox = rejected")
        XCTAssertFalse(DiskActions.childIsSafe("\(base)/not-here"), "nonexistent = rejected")
    }

    /// A test sandbox inside the allowed root (`/private/tmp/claude-`),
    /// so that `childIsSafe` is exercised where it really operates — but never
    /// in the user's real scratchpad directory.
    private func makeSandbox() throws -> String {
        let path = "/private/tmp/claude-\(getuid())-straytests-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    // MARK: - three outstanding items from the review

    /// FINDING: `subtree` built the target list from ALL readable processes.
    /// `Sampler` has always filtered by UID, this path did not filter at all — and it is the one
    /// that sends signals. `kill` would have returned EPERM, so there was no hole; but there was
    /// code that aims at other people's processes and relies on the kernel to stop it.
    func testKillTargetsOnlyOwnProcesses() {
        // launchd (PID 1) belongs to root and is the root of everything.
        XCTAssertFalse(ProcessActions.isOwnProcess(1), "launchd is not ours")

        let targets = ProcessActions.subtree(of: 1)
        XCTAssertFalse(targets.isEmpty, "our own processes must be visible from the system root")
        XCTAssertFalse(targets.contains { $0.pid == 1 },
                       "a root owned by another UID must not be a target")
        for target in targets {
            // A process can exit between building the tree and this check. A vanished
            // process is not a foreign target, so skip it (ESRCH) instead of failing.
            if kill(target.pid, 0) != 0 && errno == ESRCH { continue }
            XCTAssertTrue(ProcessActions.isOwnProcess(target.pid),
                          "target outside our own UID: PID \(target.pid)")
        }
    }

    /// We still build the tree shape from all processes — otherwise our own grandchild
    /// hanging under someone else's child would become unreachable and survive the kill.
    func testSubtreeStillReachesOwnProcessesThroughForeignAncestors() {
        let mine = ProcessActions.subtree(of: 1).map(\.pid)
        XCTAssertTrue(mine.contains(getpid()),
                      "our own process must be reachable from the system root despite foreign ancestors")
    }

    /// No signal goes out to a foreign process, even when `terminate`
    /// is called directly, bypassing `subtree`.
    func testTerminateRefusesForeignProcesses() {
        XCTAssertFalse(ProcessActions.terminate(pid: 1, graceSeconds: 0.1),
                       "launchd is not ours — no signal may go out")
        // Not via `isAlive`: `kill(pid, 0)` returns EPERM, not ESRCH, for a foreign process,
        // so `isAlive` answers "not alive" about the live launchd. That is good enough where
        // it is used (our own session PIDs only), but it does not work as proof here.
        XCTAssertTrue(ProcScanner.listPIDs().contains(1), "and indeed it did not go out")
    }

    /// FINDING: findings were killed with a single click, without confirmation.
    /// For D1 that was justified, but not for an orphan IN USE — which `OrphanDetector`
    /// marks as `.info` PRECISELY because someone is using it.
    ///
    /// A structural test: the only place in the program that calls `engine.kill`
    /// must be the confirmation screen. The rule is about the shape of the code, not one function,
    /// so it is checked against the code — just like the absence of hand-rolled sockets in the binary.
    func testOnlyTheConfirmationCardCanSendAKill() throws {
        let fm = FileManager.default
        let root = "Sources/Stray"
        try XCTSkipUnless(fm.fileExists(atPath: root), "no sources next to the test")
        var callers: [String] = []
        for case let file as String in fm.enumerator(atPath: root)!
        where file.hasSuffix(".swift") {
            let text = try String(contentsOfFile: "\(root)/\(file)", encoding: .utf8)
            if text.contains("engine.kill(") { callers.append((file as NSString).lastPathComponent) }
        }
        XCTAssertEqual(callers.sorted(), ["KillConfirmCard.swift"],
                       "killing may be invoked only from the confirmation screen, but it is called by: \(callers)")
    }

    /// The confirmation screen must tell the truth about an orphan in use: `reclaimBytes`
    /// is zero for it (we do not promise any reclaim), but the memory really does go away.
    func testKillSubjectTellsTheTruthAboutProcessesInUse() {
        let inUse = finding(detector: .orphan, severity: .info,
                            reclaimBytes: 0, subtreeBytes: 512 * 1_048_576,
                            interruptsWork: true)
        let subject = KillSubject(inUse)
        XCTAssertTrue(subject.interrupts, "an orphan in use interrupts someone's work")
        XCTAssertEqual(subject.subtreeBytes, 512 * 1_048_576,
                       "the card asks how much will DISAPPEAR, not how much we reclaim — zero would be untrue")
        XCTAssertEqual(subject.warning, L("kill.warn.inuse"))

        let spinner = finding(detector: .spinner, severity: .critical,
                              reclaimBytes: 100, subtreeBytes: 100, interruptsWork: false)
        XCTAssertFalse(KillSubject(spinner).interrupts,
                       "a loop making no progress serves nobody")
        XCTAssertNil(KillSubject(spinner).warning,
                     "with no live source and no use there is nothing to warn about")
    }

    private func finding(detector: DetectorID, severity: Severity,
                         reclaimBytes: UInt64, subtreeBytes: UInt64,
                         interruptsWork: Bool) -> Finding {
        Finding(detector: detector, severity: severity, pid: 424242, title: "next dev :3111",
                summary: "", detail: [], attribution: nil, reclaimBytes: reclaimBytes,
                command: "next dev", startedAt: Date(), descendants: 2,
                subtreeBytes: subtreeBytes, interruptsWork: interruptsWork, source: nil)
    }

    /// FINDING (performance): `contains` read UserDefaults and masked the command
    /// for EVERY finding on EVERY tick. The cache must not drift apart
    /// from the disk — otherwise "ignore" will stop working after a restart.
    func testIgnoreListCacheStaysConsistentWithDisk() {
        let key = "stray.ignoredCommands"
        let backup = UserDefaults.standard.stringArray(forKey: key)
        defer { UserDefaults.standard.set(backup, forKey: key); IgnoreList.invalidate() }
        UserDefaults.standard.removeObject(forKey: key)
        IgnoreList.invalidate()

        IgnoreList.add("node server.js --port 3000")
        XCTAssertTrue(IgnoreList.contains("node server.js --port 3000"),
                      "a freshly added entry must be visible immediately")

        // What is in memory must be what is on disk — otherwise the choice is lost after a restart.
        let onDisk = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        XCTAssertEqual(IgnoreList.all(), onDisk)

        IgnoreList.add("python train.py")
        XCTAssertEqual(IgnoreList.all(),
                       Set(UserDefaults.standard.stringArray(forKey: key) ?? []),
                       "the second write must also keep memory and disk together")
        XCTAssertTrue(IgnoreList.contains("node server.js --port 3000"),
                      "adding a second entry must not lose the first")
    }
}
