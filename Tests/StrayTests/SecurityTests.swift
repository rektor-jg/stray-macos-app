import XCTest
@testable import Stray

/// Testy regresyjne po przeglądzie bezpieczeństwa z 18.08.2026.
/// Każde znalezisko ma tu własny test, żeby nie wróciło niezauważone.
final class SecurityTests: XCTestCase {

    /// Realistyczne linie poleceń z sekretami. Wartości są zmyślone,
    /// ale ich kształt odpowiada prawdziwym tokenom.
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

    /// Fragmenty, które NIE mogą przetrwać maskowania.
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
                               "sekret przetrwał maskowanie w: \(command)\n  → \(masked)")
            }
        }
    }

    func testMaskerKeepsCommandReadable() {
        let masked = SecretMasker.mask("node deploy.js --token=ghp_AbCdEf1234567890XyZ --env prod")
        XCTAssertTrue(masked.contains("node deploy.js"), "nazwa polecenia ma zostać czytelna")
        XCTAssertTrue(masked.contains("--env prod"), "reszta argumentów ma zostać czytelna")
    }

    /// ZNALEZISKO: "Ignoruj ten proces" zapisywało pierwsze cztery tokeny komendy
    /// do UserDefaults BEZ maskowania. To plik plist na dysku, który przeżywa aplikację
    /// i którego użytkownik nigdy nie ogląda — sekret zostawał tam na zawsze.
    func testIgnoreListNeverPersistsSecrets() {
        let key = "stray.ignoredCommands"
        let backup = UserDefaults.standard.stringArray(forKey: key)
        defer { UserDefaults.standard.set(backup, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)

        for command in leaky { IgnoreList.add(command) }

        let persisted = (UserDefaults.standard.stringArray(forKey: key) ?? []).joined(separator: " ")
        for secret in mustNotSurvive {
            XCTAssertFalse(persisted.contains(secret),
                           "sekret zapisany na dysk w UserDefaults: \(secret)")
        }
    }

    func testIgnoreStillMatchesAfterTokenRotation() {
        let key = "stray.ignoredCommands"
        let backup = UserDefaults.standard.stringArray(forKey: key)
        defer { UserDefaults.standard.set(backup, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)

        // Maskowanie sprowadza token do stałej, więc rotacja klucza nie gubi wyboru użytkownika.
        IgnoreList.add("node deploy.js --token=ghp_AAAAAAAAAAAAAAAAAAAA --env prod")
        XCTAssertTrue(
            IgnoreList.contains("node deploy.js --token=ghp_BBBBBBBBBBBBBBBBBBBB --env prod"),
            "ignorowanie ma przeżyć rotację tokenu")
    }

    /// Maskowanie musi być liniowe — narzędzie powstałe z powodu catastrophic backtrackingu
    /// nie może samo się na nim zawiesić.
    func testMaskerStaysLinearOnHostileInput() {
        for hostile in [String(repeating: "sk-", count: 50_000),
                        String(repeating: "Bearer ", count: 20_000),
                        String(repeating: "--token=", count: 20_000)] {
            let started = Date()
            _ = SecretMasker.mask(hostile)
            XCTAssertLessThan(Date().timeIntervalSince(started), 2.0,
                              "maskowanie musi być liniowe")
        }
    }

    /// ZNALEZISKO: piaskownica kasowania musi odrzucać przejścia w górę drzewa.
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
                                 "piaskownica musi odrzucić: \(hostile)")
        }
    }

    /// ZNALEZISKO: między skanem a kliknięciem "Ubij" proces mógł umrzeć,
    /// a jądro mogło nadać ten sam PID czemuś innemu.
    func testKillGuardRejectsMismatchedStartTime() {
        let me = getpid()
        XCTAssertFalse(
            ProcessActions.startMatches(pid: me, expected: Date(timeIntervalSince1970: 0)),
            "inny czas startu = inny proces, nie wolno go tknąć")
        XCTAssertEqual(ProcessActions.terminateTree(pid: me,
                                                    expectedStart: Date(timeIntervalSince1970: 0)),
                       0, "strażnik musi zatrzymać ubijanie zanim cokolwiek zrobi")
    }

    func testKillGuardAcceptsMatchingStartTime() {
        let me = getpid()
        guard let (_, _, _, _, started) = ProcScanner.sample(me, at: Date()) else {
            return XCTFail("nie da się odczytać własnego procesu")
        }
        XCTAssertTrue(ProcessActions.startMatches(pid: me, expected: started))
    }

    /// ZNALEZISKO: strażnik recyklingu PID-u działał TYLKO na korzeniu drzewa i TYLKO raz,
    /// na wejściu. Potomkowie nie byli sprawdzani wcale, a SIGKILL leciał 5 s po SIGTERM
    /// bez ponownego sprawdzenia — czyli w numer, który mógł już należeć do kogoś innego.
    /// Ubicie poddrzewa trwa do 5 s na proces, więc to okno jest realne, nie teoretyczne.
    func testEveryTargetCarriesItsStartTime() {
        let targets = ProcessActions.subtree(of: getpid())
        XCTAssertFalse(targets.isEmpty, "własny proces musi być w swoim poddrzewie")
        guard let (_, _, _, _, started) = ProcScanner.sample(getpid(), at: Date()) else {
            return XCTFail("nie da się odczytać własnego procesu")
        }
        guard let me = targets.first(where: { $0.pid == getpid() }) else {
            return XCTFail("korzeń musi być na liście celów")
        }
        XCTAssertEqual(me.startedAt.timeIntervalSince1970, started.timeIntervalSince1970,
                       accuracy: 1.0,
                       "każdy cel musi nieść czas startu — sam numer nie jest adresem")
    }

    /// Sygnał nie ma prawa wyjść, jeśli czas startu się nie zgadza — także dla
    /// pojedynczego procesu, nie tylko przez `terminateTree`.
    func testTerminateRefusesMismatchedStartTime() {
        XCTAssertFalse(
            ProcessActions.terminate(pid: getpid(),
                                     expectedStart: Date(timeIntervalSince1970: 0),
                                     graceSeconds: 0.1),
            "niezgodny czas startu musi zatrzymać sygnał, zanim zostanie wysłany")
    }

    /// Dowód, że przy całej tej ostrożności ubijanie NADAL UBIJA — i to całe drzewo.
    ///
    /// Test buduje prawdziwe poddrzewo (`sh` → `sleep`), więc dotyka jądra, a nie atrapy.
    /// Jest bezpieczny: procesy są własne, świeżo utworzone i nic poza nim ich nie zna.
    func testTerminateTreeKillsRootAndChild() throws {
        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = ["-c", "/bin/sleep 30 & /bin/sleep 30"]
        try sh.run()
        let root = sh.processIdentifier
        defer { if ProcessActions.isAlive(root) { kill(root, SIGKILL) } }

        // chwila na to, żeby dziecko zdążyło powstać
        Thread.sleep(forTimeInterval: 0.5)

        guard let (_, _, _, _, started) = ProcScanner.sample(root, at: Date()) else {
            return XCTFail("nie da się odczytać świeżo uruchomionego procesu")
        }
        XCTAssertGreaterThanOrEqual(ProcessActions.subtree(of: root).count, 2,
                                    "poddrzewo musi objąć powłokę i jej dziecko")

        let killed = ProcessActions.terminateTree(pid: root, expectedStart: started,
                                                  graceSeconds: 2.0)
        XCTAssertGreaterThanOrEqual(killed, 2, "ubite ma być całe drzewo, nie sam korzeń")
        XCTAssertFalse(ProcessActions.isAlive(root), "korzeń musi zniknąć")
    }

    /// ZNALEZISKO: dopasowanie nazwy agenta szło po przedrostku, więc usługa systemowa
    /// Apple `CursorUIViewService` (od kursora tekstowego, nie od edytora Cursor)
    /// była liczona jako proces AI i zawyżała ślad.
    func testAgentMatchingRejectsSystemServices() {
        XCTAssertFalse(AgentSignatures.isAgent("CursorUIViewService"),
                       "usługa systemowa Apple to nie agent AI")
        XCTAssertFalse(AgentSignatures.isAgent(
            name: "CursorUIViewService",
            command: "/System/Library/PrivateFrameworks/TextInputUIMacHelper.framework/"
                   + "Versions/A/XPCServices/CursorUIViewService.xpc/Contents/MacOS/CursorUIViewService"))
        // cokolwiek spod /System/ jest odrzucane niezależnie od nazwy
        XCTAssertFalse(AgentSignatures.isAgent(name: "claude",
                                               command: "/System/Library/CoreServices/claude"))
    }

    func testAgentMatchingStillCatchesRealAgents() {
        for name in ["claude", "claude.exe", "Claude", "codex", "cursor", "aider"] {
            XCTAssertTrue(AgentSignatures.isAgent(name), "\(name) musi być rozpoznane")
        }
        XCTAssertTrue(AgentSignatures.isAgent("Claude Helper (Renderer)"),
                      "procesy pomocnicze aplikacji desktopowej też się liczą")
        XCTAssertTrue(AgentSignatures.isAgent(
            name: "claude.exe",
            command: "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe"))
    }

    /// Czytanie cudzego środowiska oznacza przechodzenie obok żywych sekretów —
    /// obok znaczników agenta leży CLAUDE_CODE_MESSAGING_TOKEN.
    /// Parser ma prawo wziąć wyłącznie nazwane klucze.
    func testEnvironmentReaderTakesOnlyNamedKeys() {
        // Odczyt środowiska WŁASNEGO procesu testowego: ma tam być pełno zmiennych,
        // ale żadna wartość sekretna nie może trafić do struktury wynikowej.
        let info = ProcScanner.processInfo(getpid())
        let mirror = String(describing: info.agent as Any)
        for forbidden in ["TOKEN", "SECRET", "PASSWORD", "cc-socks"] {
            XCTAssertFalse(mirror.contains(forbidden),
                           "wartość sekretna wyciekła do AgentEnv: \(forbidden)")
        }
    }

    /// „13 agentów" mieszało sesje CLI z aplikacją desktopową i mostkami.
    func testAgentKindSeparatesSessionsFromDesktopApp() {
        XCTAssertEqual(AgentSignatures.kind(name: "claude", command: "/opt/homebrew/bin/claude",
                                            tty: "ttys000"), .cliSession)
        XCTAssertEqual(AgentSignatures.kind(name: "Claude Helper (Renderer)",
                                            command: "/Applications/Claude.app/Contents/Frameworks/Claude Helper (Renderer).app/Contents/MacOS/Claude Helper (Renderer)",
                                            tty: nil), .desktopApp)
        XCTAssertEqual(AgentSignatures.kind(name: "claude.exe",
                                            command: "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe",
                                            tty: nil), .helper,
                       "agent bez terminala to mostek/infrastruktura, nie sesja")
        XCTAssertNil(AgentSignatures.kind(name: "node", command: "/usr/local/bin/node", tty: "ttys000"))
    }

    /// Aplikacja nie ma prawa wychodzić do sieci — czyta cudze linie poleceń,
    /// więc każde połączenie byłoby kanałem wycieku.
    /// Do wersji 0.2.0 ten test sprawdzał, że binarka NIE LINKUJE ŻADNYCH symboli
    /// sieciowych. Sprawdzanie aktualizacji tę gwarancję zmieniło, więc musiała zostać
    /// zastąpiona — ale nie samą deklaracją w README.
    ///
    /// Zostaje węższa i nadal twarda: jedynym wyjściem do sieci wolno być URLSession,
    /// czyli ścieżce, którą da się obejrzeć w jednym pliku i sprawdzić testem niżej.
    /// Gniazda BSD w tej binarce oznaczałyby własny, nieaudytowalny kanał — a Stray
    /// czyta zmienne środowiskowe cudzych procesów i przechodzi obok żywych tokenów.
    func testNoHandRolledSocketsLinked() throws {
        let binary = ".build/debug/StrayPackageTests.xctest/Contents/MacOS/StrayPackageTests"
        try XCTSkipUnless(FileManager.default.fileExists(atPath: binary), "brak zbudowanej binarki")
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/nm")
        task.arguments = ["-u", binary]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        try task.run()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        task.waitUntilExit()
        for forbidden in ["_socket", "_connect", "_bind", "_listen", "_sendto", "_recvfrom"] {
            XCTAssertFalse(out.contains("\n\(forbidden)\n") || out.hasSuffix(forbidden),
                           "własne gniazdo w binarce: \(forbidden)")
        }
    }

    /// Świeża instalacja nie ma prawa odezwać się do sieci sama z siebie.
    func testUpdateCheckIsOffByDefault() throws {
        let suite = "stray.tests.updates"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(defaults.bool(forKey: UpdateChecker.enabledKey),
                       "brak wpisu musi znaczyć: wyłączone")
    }

    /// Dokładnie to, co wychodzi z tej binarki do sieci — obejrzane bez dotykania sieci.
    func testUpdateRequestCarriesNothingAboutTheMachine() throws {
        let r = UpdateChecker.request()
        let url = try XCTUnwrap(r.url)

        XCTAssertEqual(url, UpdateChecker.endpoint, "adres jest przypięty, nie konfigurowalny")
        XCTAssertEqual(url.scheme, "https")
        XCTAssertNil(URLComponents(url: url, resolvingAgainstBaseURL: false)?.query,
                     "żadnych parametrów zapytania")
        XCTAssertEqual(r.httpMethod, "GET")
        XCTAssertNil(r.httpBody, "GET bez treści — nie ma czym wysłać niczego o maszynie")
        XCTAssertNil(r.httpBodyStream)

        let headers = r.allHTTPHeaderFields ?? [:]
        XCTAssertEqual(Set(headers.keys), ["Accept", "User-Agent"],
                       "żadnych dodatkowych nagłówków")
        XCTAssertEqual(headers["User-Agent"], "Stray",
                       "User-Agent bez wersji aplikacji i bez wersji systemu")
        XCTAssertFalse(headers.values.contains { $0.contains(UpdateChecker.currentVersion) },
                       "wersja aplikacji nie wychodzi w nagłówkach")
    }

    /// „0.10.0" jest nowsze niż „0.9.0". Porównanie leksykograficzne twierdziłoby inaczej
    /// i po dziesiątym wydaniu plakietka zamilkłaby na zawsze.
    func testVersionComparisonIsNumericNotLexicographic() {
        XCTAssertTrue(UpdateChecker.isNewer("0.10.0", than: "0.9.0"))
        XCTAssertFalse(UpdateChecker.isNewer("0.9.0", than: "0.10.0"))
        XCTAssertTrue(UpdateChecker.isNewer("v1.0.0", than: "0.9.9"))
        XCTAssertFalse(UpdateChecker.isNewer("0.2.0", than: "0.2.0"), "ta sama wersja to nie update")
        XCTAssertFalse(UpdateChecker.isNewer("0.1.0", than: "0.2.0"))
        XCTAssertTrue(UpdateChecker.isNewer("0.3.0-beta1", than: "0.2.0"))
    }
}
