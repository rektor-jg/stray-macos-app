import Foundation

/// The ONLY place in this program that reaches out to the network.
///
/// Until now the binary physically could not do this, and that was a deliberate part of the product,
/// enforced by a test that sweeps the symbols with `nm`. That guarantee meant more here
/// than in an ordinary app: Stray reads the ENVIRONMENT VARIABLES OF OTHER PEOPLE'S PROCESSES,
/// i.e. it walks past tokens, API keys and passwords. "This binary cannot reach
/// the network" was part of its credibility, not a decoration.
///
/// Since the guarantee has changed, it has to be replaced with something verifiable,
/// not merely a declaration. Hence the shape of this type:
///
///   · **Off by default.** Without a deliberate opt-in, not a single connection is made.
///   · **One pinned address**, built in a separate function so that a test can inspect
///     exactly what goes out — the method, the headers and the absence of a body.
///   · **A GET request with no body.** There is nothing to send anything about the machine with.
///   · **An ephemeral session** — no cookies, no cache, no credential storage.
///   · **A `User-Agent` without the version and without the OS.** The default URLSession header gives away
///     the app name, its version and the macOS version; we override it with a constant.
///   · **Downloads nothing and installs nothing.** At most it opens a browser.
///
/// There is deliberately NO automatic installation here. A program that replaces its own
/// binary has to have an update channel trustworthy to the level of what the program
/// reads — and that is a separate, much bigger decision than a badge in the footer.
@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    struct Available: Sendable, Equatable {
        let version: String
        let url: URL
    }

    /// The address is pinned permanently. It does not come from configuration or from a server response,
    /// so it cannot be redirected by anything short of a code change.
    static let endpoint = URL(string:
        "https://api.github.com/repos/rektor-jg/stray-macos-app/releases/latest")!

    /// Not `private` — a test verifies that under THIS key a missing entry means "disabled".
    static let enabledKey = "stray.updates.enabled"
    private static let lastCheckKey = "stray.updates.lastCheck"
    /// Once a day. Checking on every launch would turn the badge into a launch counter.
    private static let interval: TimeInterval = 24 * 60 * 60

    @Published private(set) var available: Available?
    @Published private(set) var lastError: String?

    /// Defaults to `false`. `UserDefaults.bool(forKey:)` returns `false` for a missing
    /// key, so a fresh install never contacts the network on its own.
    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            if isEnabled {
                Task { await check(force: true) }
            } else {
                available = nil
                lastError = nil
            }
        }
    }

    private init() {
        isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
    }

    nonisolated static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    /// The request is built separately from sending it — so that it can be inspected in a test
    /// without touching the network. `nonisolated` because it touches no state: if it required
    /// the main actor, auditing what goes out would be harder than the code itself.
    nonisolated static func request() -> URLRequest {
        var r = URLRequest(url: endpoint)
        r.httpMethod = "GET"
        r.httpBody = nil
        r.timeoutInterval = 10
        r.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        // A constant, without the version and the OS — the default header would give away both.
        r.setValue("Stray", forHTTPHeaderField: "User-Agent")
        return r
    }

    func startIfEnabled() {
        guard isEnabled else { return }
        Task { await check() }
    }

    func check(force: Bool = false) async {
        guard isEnabled else { return }
        if !force, let last = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date,
           Date().timeIntervalSince(last) < Self.interval {
            return
        }

        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        // We set the marker BEFORE the request, not after a successful response.
        //
        // Otherwise only success is rate-limited: a repo with no releases returns 404, no network
        // throws an exception — and in both cases the attempt would happen on EVERY launch.
        // The one-day pause is meant to apply to attempts, not to results.
        UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)

        do {
            let (data, response) = try await session.data(for: Self.request())
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                lastError = L("update.error"); return
            }
            let release = try JSONDecoder().decode(Release.self, from: data)
            // The server's response is DATA, not an instruction — both values go through
            // the gate before anything from them reaches the UI.
            guard let url = Self.releaseURL(release.html_url),
                  let latest = Self.sanitizedTag(release.tag_name) else {
                available = nil; lastError = nil; return
            }
            available = Self.isNewer(latest, than: Self.currentVersion)
                ? Available(version: Self.normalize(latest), url: url)
                : nil
            lastError = nil
        } catch {
            // No network is not an app failure — this tool is supposed to work offline.
            lastError = L("update.error")
        }
    }

    /// Only these two fields. We do not care about the rest of GitHub's response and it is not parsed.
    private struct Release: Decodable {
        let tag_name: String
        let html_url: String
    }

    /// The address from the server response — the ONLY data from the network that in this program
    /// reaches `NSWorkspace.open` (via the `Link` in the footer, `RootView`).
    ///
    /// `URL(string:)` is not validation. It lets through `file:///Applications/…`,
    /// `vscode://…` and any other scheme registered by any installed
    /// app — meaning a click on the "new version available" badge could launch a
    /// program instead of opening a web page. Without this gate the sentence in the header of this file
    /// ("at most it opens a browser") was a declaration, not a fact.
    ///
    /// The bar for entry here is LOWER than for replacing the release itself: the DMG is signed with
    /// Developer ID, notarized and pinned by `sha256` in the Homebrew formula.
    /// `html_url` has none of those three protections — a proxy intercepting
    /// TLS with a trusted root or a hijacked GitHub account is enough.
    ///
    /// The comparison goes BY LABELS, not by string suffix. `hasSuffix(".github.com")`
    /// let through the host `.github.com` — with an empty label at the start. The scheme and host
    /// are case-insensitive in URLs (RFC 3986), so a case-sensitive
    /// comparison rejected `HTTPS://GitHub.com` — a perfectly valid address.
    /// That direction of error is not dangerous, but it silently costs the whole feature:
    /// the badge would never appear and nobody would find out why.
    nonisolated static func releaseURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2,
              labels.allSatisfy({ !$0.isEmpty }),
              labels.suffix(2).joined(separator: ".") == "github.com" else { return nil }
        return url
    }

    /// The version tag also comes from the network and also ends up in the UI.
    /// A version has a shape: digits, dots, an optional `v` and a pre-release suffix.
    /// Anything outside that is rejected instead of making it into a string in the footer.
    nonisolated static func sanitizedTag(_ raw: String) -> String? {
        guard (1...32).contains(raw.count) else { return nil }
        let allowed = CharacterSet(charactersIn:
            "0123456789.-+_abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        guard raw.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return raw
    }

    nonisolated static func normalize(_ tag: String) -> String {
        tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
    }

    /// Comparison by numeric components, not lexicographic — otherwise "0.10.0"
    /// would come out older than "0.9.0".
    nonisolated static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = parts(candidate), b = parts(current)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    nonisolated private static func parts(_ version: String) -> [Int] {
        normalize(version)
            .split(separator: "-").first.map(String.init)?          // strip "-beta1"
            .split(separator: ".").map { Int($0) ?? 0 } ?? []
    }
}
