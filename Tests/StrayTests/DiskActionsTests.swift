import XCTest
@testable import Stray

/// Tests for the deletion guards. A bug here means losing someone else's data,
/// so every guard gets its own test instead of one "works in general" test.
final class DiskActionsTests: XCTestCase {

    private var sandbox: URL!

    override func setUpWithError() throws {
        // ~/.cache is one of the allowed roots, so the tests run
        // in the same sandbox as production — not next to it.
        sandbox = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/stray-tests-\(getpid())")
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: sandbox)
    }

    private func item(path: String, safe: Bool = true,
                      category: DiskCategory = .agentData, bytes: UInt64 = 1024,
                      confidence: Confidence = .measured) -> DiskItem {
        DiskItem(path: path, displayName: "test", bytes: bytes, category: category,
                 confidenceRaw: confidence.rawValue, safeToDelete: safe,
                 note: "", suggestedCommand: nil)
    }

    // MARK: - list order

    /// The disk list is in practice a recommendation: the user reads from the top and
    /// deletes from the top. Sorting by size alone therefore put the largest npm cache
    /// first — an entry INFERRED from circumstantial evidence — and pushed the measured
    /// agent directories down. Sure things belong on top regardless of size.
    func testMeasuredItemsComeFirstRegardlessOfSize() {
        var report = DiskReport()
        report.items = [
            item(path: "/a", bytes: 40_000_000_000, confidence: .inferred),   // largest
            item(path: "/b", bytes: 1_048_576, confidence: .measured),        // smallest
            item(path: "/c", bytes: 5_000_000_000, confidence: .traced),
        ]

        let groups = report.groupedByConfidence()

        XCTAssertEqual(groups.map(\.0), [.measured, .traced, .inferred],
                       "measured on top, inferred at the bottom")
        XCTAssertEqual(groups.first?.1.first?.path, "/b",
                       "the smallest measured entry beats 40 GB of inferred ones")
    }

    /// Empty tiers must never leave empty headers on screen.
    func testEmptyConfidenceTiersAreOmitted() {
        var report = DiskReport()
        report.items = [item(path: "/a", confidence: .measured)]
        XCTAssertEqual(report.groupedByConfidence().map(\.0), [.measured])
    }

    // MARK: - guard 1: only items marked safe

    func testRefusesItemNotMarkedSafe() {
        let target = sandbox.appendingPathComponent("x")
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        XCTAssertThrowsError(try DiskActions.validate(item(path: target.path, safe: false))) {
            guard case DiskActionError.notDeletable = $0 else {
                return XCTFail("wrong reason: \($0)")
            }
        }
    }

    // MARK: - guard 2: path sandbox

    func testRefusesPathOutsideSandbox() {
        // The directory exists and is "safe", but it lies outside the allowed roots.
        let outside = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents").path
        XCTAssertThrowsError(try DiskActions.validate(item(path: outside))) {
            guard case DiskActionError.outsideSandbox = $0 else {
                return XCTFail("wrong reason: \($0)")
            }
        }
    }

    func testRefusesSystemPaths() {
        for path in ["/System/Library", "/usr/bin", "/"] {
            XCTAssertThrowsError(try DiskActions.validate(item(path: path)),
                                 "must not touch \(path)")
        }
    }

    // MARK: - guard 3: symlinks

    func testRefusesSymlink() throws {
        let real = sandbox.appendingPathComponent("real")
        let link = sandbox.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        XCTAssertThrowsError(try DiskActions.validate(item(path: link.path))) {
            guard case DiskActionError.symlink = $0 else { return XCTFail("wrong reason: \($0)") }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: real.path),
                      "the symlink target must stay untouched")
    }

    // MARK: - guard 4: a dead artifact must still be dead

    func testRefusesDeadArtifactWhoseProjectReturned() throws {
        let derived = sandbox.appendingPathComponent("Runner-abc")
        try FileManager.default.createDirectory(at: derived, withIntermediateDirectories: true)
        // WorkspacePath points to a directory that EXISTS — the project is back
        let plist: [String: Any] = ["WorkspacePath": sandbox.path]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: derived.appendingPathComponent("info.plist"))

        XCTAssertThrowsError(
            try DiskActions.validate(item(path: derived.path, category: .deadArtifact))
        ) {
            guard case DiskActionError.projectCameBack = $0 else {
                return XCTFail("wrong reason: \($0)")
            }
        }
    }

    func testAllowsDeadArtifactWhoseProjectIsReallyGone() throws {
        let derived = sandbox.appendingPathComponent("Runner-def")
        try FileManager.default.createDirectory(at: derived, withIntermediateDirectories: true)
        let plist: [String: Any] = ["WorkspacePath": "/no/such/path/App.xcworkspace"]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: derived.appendingPathComponent("info.plist"))

        XCTAssertNoThrow(try DiskActions.validate(item(path: derived.path, category: .deadArtifact)))
    }

    // MARK: - protecting a running session

    func testFreshDirectoryIsNotStale() throws {
        let fresh = sandbox.appendingPathComponent("active-session")
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
        XCTAssertFalse(DiskActions.isStale(fresh.path),
                       "a directory touched a moment ago belongs to a running session")
    }

    func testOldDirectoryIsStale() throws {
        let old = sandbox.appendingPathComponent("old-session")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-48 * 3600)], ofItemAtPath: old.path)
        XCTAssertTrue(DiskActions.isStale(old.path))
    }

    /// Regression from real life: when this code was written, the scratchpad directory
    /// held a session directory modified 37 minutes earlier — i.e. a running one.
    func testScratchpadRootDetection() {
        XCTAssertTrue(DiskActions.isScratchpadRoot("/private/tmp/claude-501"))
        XCTAssertFalse(DiskActions.isScratchpadRoot("/private/tmp/claude-501/-Users-someone"),
                       "a session subdirectory is not a root — deletion goes by children")
    }

    /// Regression from a dry run: `standardizingPath` turned `/private/tmp` into `/tmp`,
    /// so the sandbox rejected the scratchpad directory that it had itself marked as
    /// safe to delete.
    func testScratchpadRootPassesSandbox() throws {
        let root = "/private/tmp/claude-501"
        try XCTSkipUnless(FileManager.default.fileExists(atPath: root),
                          "no scratchpad directory on this machine")
        XCTAssertNoThrow(try DiskActions.validate(item(path: root)),
                         "the scratchpad directory must pass the sandbox")
    }

    func testNormalizeUnifiesTmpForms() {
        XCTAssertEqual(DiskActions.normalize("/tmp/claude-501"),
                       DiskActions.normalize("/private/tmp/claude-501"))
    }

    func testScratchpadRootDetectionAcrossTmpForms() {
        XCTAssertTrue(DiskActions.isScratchpadRoot("/tmp/claude-501"))
        XCTAssertTrue(DiskActions.isScratchpadRoot("/private/tmp/claude-501"))
        XCTAssertFalse(DiskActions.isScratchpadRoot("/private/tmp/claude-501/-Users-someone"))
    }

    // MARK: - actual deletion

    func testPermanentDeleteRemovesAndReportsBytes() throws {
        let victim = sandbox.appendingPathComponent("junk")
        try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 40_000).write(to: victim.appendingPathComponent("blob.bin"))

        let freed = try DiskActions.deletePermanently(item(path: victim.path, bytes: 40_000))
        XCTAssertFalse(FileManager.default.fileExists(atPath: victim.path))
        XCTAssertEqual(freed, 40_000)
    }

    func testValidateRejectsVanishedItem() {
        XCTAssertThrowsError(
            try DiskActions.validate(item(path: sandbox.appendingPathComponent("missing").path))
        ) {
            guard case DiskActionError.vanished = $0 else { return XCTFail("wrong reason: \($0)") }
        }
    }
}
