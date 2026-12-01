import Foundation

/// Shared disk reading for the scanner and for deletion.
///
/// Previously the same code lived in two files under two names (`size(of:)`
/// and `directorySize`), which meant a fix in one place bypassed the other —
/// and this is exactly the code that decides how much we promise to reclaim and what may be deleted.
enum FileMeasure {

    /// `du -sk`. A deliberate shell-out: on APFS there is no cheap API for directory size,
    /// and our own recursion over FileManager is slower than du.
    static func size(_ path: String) -> UInt64? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/du")
        task.arguments = ["-sk", path]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8),
              let kb = UInt64(text.split(separator: "\t").first?
                  .trimmingCharacters(in: .whitespaces) ?? "") else { return nil }
        return kb * 1024
    }

    /// Several measurements at once. `du` waits mostly on the disk, not on the CPU,
    /// so parallelism cuts a full scan by several times.
    static func sizes(_ paths: [String], maxConcurrent: Int = 6) -> [String: UInt64] {
        var result: [String: UInt64] = [:]
        let lock = NSLock()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = maxConcurrent
        for path in paths {
            queue.addOperation {
                guard let bytes = size(path) else { return }
                lock.lock(); result[path] = bytes; lock.unlock()
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        return result
    }

    /// `WorkspacePath` from the DerivedData directory's `info.plist` — the path of the project
    /// this build was produced for.
    static func workspacePath(plist: String) -> String? {
        guard let data = FileManager.default.contents(atPath: plist),
              let obj = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = obj as? [String: Any] else { return nil }
        return dict["WorkspacePath"] as? String
    }

    /// The current user's scratchpads directory.
    ///
    /// The number in the name is the UID, not a constant — hardcoding `501` meant that on every
    /// other account the scan silently found nothing.
    static var scratchpadRoot: String { "/private/tmp/claude-\(getuid())" }
    static var scratchpadPrefix: String { "/private/tmp/claude-" }
}
