import XCTest
@testable import Stray

/// Demo mode shows made-up PIDs and paths. On a real machine those numbers
/// could belong to anything, so no demo action may ever touch the system.
@MainActor
final class DemoTests: XCTestCase {
    func testDemoLoadsAStoryWithoutSampling() {
        let engine = Engine()
        engine.startDemo()
        XCTAssertTrue(engine.isDemo)
        XCTAssertEqual(Set(engine.findings.map(\.detector)), [.spinner, .orphan, .leak],
                       "the demo must show every detector")
        XCTAssertNotNil(engine.diskReport)
    }

    func testDemoNeverScansTheDisk() {
        let engine = Engine()
        engine.startDemo()
        engine.scanDisk()
        XCTAssertNil(engine.diskStage, "the disk scan must not start in demo mode")
    }

    func testDemoKillOnlyRemovesTheRow() throws {
        let engine = Engine()
        engine.startDemo()
        let finding = try XCTUnwrap(engine.findings.first)
        // Had this gone to ProcessActions, the signal would have hit a real process with that PID.
        engine.kill(KillSubject(finding))
        XCTAssertFalse(engine.findings.contains { $0.pid == finding.pid })
    }

    func testDemoIgnoreDoesNotTouchThePersistentList() throws {
        let engine = Engine()
        engine.startDemo()
        let finding = try XCTUnwrap(engine.findings.first)
        XCTAssertFalse(IgnoreList.contains(finding.command))
        engine.ignore(finding)
        XCTAssertFalse(IgnoreList.contains(finding.command), "demo wrote itself into the ignore list")
    }

    func testDemoDeleteNeverReachesTheFilesystem() throws {
        let engine = Engine()
        engine.startDemo()
        let item = try XCTUnwrap(engine.diskReport?.items.first { $0.safeToDelete })
        engine.deleteDisk([item], permanent: true)
        XCTAssertFalse(engine.isDeleting, "deletion must not start in the background in demo mode")
        XCTAssertFalse(engine.diskReport?.items.contains { $0.path == item.path } ?? true)
    }
}
