import Foundation

/// Processes the user asked not to be asked about again.
///
/// Persistent across launches, so it is written to disk — and that is exactly why
/// the fingerprint is masked BEFORE it is saved. Without that, `--token=ghp_…` from
/// the command line would stay in the plist file in plain form forever.
enum IgnoreList {

    private static let defaultsKey = "stray.ignoredCommands"

    /// Fingerprints held in memory.
    ///
    /// `Policy.filter` calls `contains` for EVERY finding on EVERY tick, and each call
    /// rebuilt the `Set` from `UserDefaults` and ran the command line through 44 masking
    /// patterns. MEASURED: 0.075 ms per call — with ten findings that is 0.025% of a core,
    /// i.e. almost the whole budget the footer advertises as the cost of the ENTIRE app.
    /// The list changes only through `add`, so reading from disk on every tick bought nothing.
    private static let lock = NSLock()
    private static var cache: Set<String>?

    static func all() -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        if let cache { return cache }
        let fresh = Set(UserDefaults.standard.stringArray(forKey: defaultsKey) ?? [])
        cache = fresh
        return fresh
    }

    static func add(_ command: String) {
        var current = all()
        current.insert(fingerprint(command))
        lock.lock()
        UserDefaults.standard.set(Array(current), forKey: defaultsKey)
        cache = current            // the write and the cache change together
        lock.unlock()
    }

    /// Drops the cache. Needed wherever `UserDefaults` changes bypassing `add` —
    /// that is, in tests.
    static func invalidate() {
        lock.lock(); cache = nil; lock.unlock()
    }

    static func contains(_ command: String) -> Bool {
        all().contains(fingerprint(command))
    }

    /// A fingerprint that is robust to changes of PID and temporary paths — otherwise
    /// "ignore this process" would stop working after every server restart.
    ///
    /// Masking BEFORE saving is mandatory here, not cosmetic: this value lands in
    /// UserDefaults, i.e. a plist file on disk that outlives the app and that the user
    /// never looks at. Without it, `--token=ghp_…` from the command line would stay there
    /// in plain form forever.
    ///
    /// The side effect is desirable: two commands that differ only in the token produce
    /// the same fingerprint, so "ignore" survives key rotation.
    private static func fingerprint(_ command: String) -> String {
        SecretMasker.mask(command.split(separator: " ").prefix(4).joined(separator: " "))
    }
}
