import XCTest
@testable import Stray

/// Tryb demo pokazuje zmyślone PID-y i ścieżki. Na prawdziwej maszynie te numery
/// mogą należeć do czegokolwiek, więc żadna akcja z demo nie ma prawa dotknąć systemu.
@MainActor
final class DemoTests: XCTestCase {
    func testDemoLoadsAStoryWithoutSampling() {
        let engine = Engine()
        engine.startDemo()
        XCTAssertTrue(engine.isDemo)
        XCTAssertEqual(Set(engine.findings.map(\.detector)), [.spinner, .orphan, .leak],
                       "demo ma pokazać każdy detektor")
        XCTAssertNotNil(engine.diskReport)
    }

    func testDemoNeverScansTheDisk() {
        let engine = Engine()
        engine.startDemo()
        engine.scanDisk()
        XCTAssertNil(engine.diskStage, "skan dysku nie może wystartować w demo")
    }

    func testDemoKillOnlyRemovesTheRow() throws {
        let engine = Engine()
        engine.startDemo()
        let finding = try XCTUnwrap(engine.findings.first)
        // Gdyby to poszło do ProcessActions, sygnał trafiłby w prawdziwy proces o tym PID-zie.
        engine.kill(KillSubject(finding))
        XCTAssertFalse(engine.findings.contains { $0.pid == finding.pid })
    }

    func testDemoIgnoreDoesNotTouchThePersistentList() throws {
        let engine = Engine()
        engine.startDemo()
        let finding = try XCTUnwrap(engine.findings.first)
        XCTAssertFalse(IgnoreList.contains(finding.command))
        engine.ignore(finding)
        XCTAssertFalse(IgnoreList.contains(finding.command), "demo zapisało się do listy ignorowanych")
    }

    func testDemoDeleteNeverReachesTheFilesystem() throws {
        let engine = Engine()
        engine.startDemo()
        let item = try XCTUnwrap(engine.diskReport?.items.first { $0.safeToDelete })
        engine.deleteDisk([item], permanent: true)
        XCTAssertFalse(engine.isDeleting, "w demo kasowanie nie może ruszyć w tle")
        XCTAssertFalse(engine.diskReport?.items.contains { $0.path == item.path } ?? true)
    }
}
