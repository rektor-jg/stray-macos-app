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
        defer { UserDefaults.standard.set(backup, forKey: key); IgnoreList.invalidate() }
        UserDefaults.standard.removeObject(forKey: key)
        IgnoreList.invalidate()   // zapis z pominięciem add() nie unieważnia jej sam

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
        defer { UserDefaults.standard.set(backup, forKey: key); IgnoreList.invalidate() }
        UserDefaults.standard.removeObject(forKey: key)
        IgnoreList.invalidate()   // zapis z pominięciem add() nie unieważnia jej sam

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
        // Ścieżka NIE może być wpisana na sztywno. Była: `.build/debug/StrayPackageTests.xctest`,
        // a Swift Build (toolchain 6.4) nazywa pakiet `StrayTests.xctest` i kładzie go gdzie
        // indziej — test po cichu przeszedł w „pominięty" przy każdym uruchomieniu.
        // Pakiet testów zawiera kod modułu Stray, więc wystarczy binarka, w której właśnie
        // działamy; jeśli obok leży sama aplikacja, sprawdzamy także ją.
        let testBinary = try XCTUnwrap(Bundle(for: SecurityTests.self).executablePath,
                                       "pakiet testów bez binarki")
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
            XCTAssertTrue(out.contains("_proc_pid"), "nm nie widzi kodu Stray w \(binary)")
            for forbidden in ["_socket", "_connect", "_bind", "_listen", "_sendto", "_recvfrom"] {
                XCTAssertFalse(out.contains("\n\(forbidden)\n") || out.hasSuffix(forbidden),
                               "własne gniazdo w \(binary): \(forbidden)")
            }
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

    // MARK: - przegląd z 27.08.2026

    /// ZNALEZISKO: `html_url` z odpowiedzi GitHuba szło prosto do `URL(string:)`,
    /// a stamtąd do `Link` w stopce — czyli do `NSWorkspace.open`. `URL(string:)`
    /// nie jest walidacją: przepuszcza `file://` i każdy schemat zarejestrowany przez
    /// dowolną zainstalowaną aplikację. Kliknięcie plakietki „dostępna nowa wersja"
    /// mogło uruchomić program zamiast otworzyć stronę.
    func testUpdateURLRejectsEverythingButGitHubOverHTTPS() {
        for hostile in [
            "file:///Applications/Calculator.app",
            "file:///tmp/evil.sh",
            "vscode://file/etc/passwd",
            "javascript:alert(1)",
            "http://github.com/x/y",                    // bez TLS
            "https://github.com.evil.test/x/y",         // sufiks-doklejka
            "https://evil.test/github.com/x/y",
            "https://raw.githubusercontent.com/x/y",    // inny host GitHuba to nadal nie github.com
            "",
        ] {
            XCTAssertNil(UpdateChecker.releaseURL(hostile),
                         "adres z sieci musi zostać odrzucony: \(hostile)")
        }
    }

    func testUpdateURLStillAcceptsRealReleasePages() throws {
        let real = "https://github.com/rektor-jg/stray-macos-app/releases/tag/v0.4.0"
        XCTAssertEqual(UpdateChecker.releaseURL(real)?.absoluteString, real)
        for good in ["https://www.github.com/x/y", "https://a.b.github.com/x",
                     "https://user@github.com/x/y",
                     // Schemat i host są nierozróżnialne co do wielkości liter (RFC 3986).
                     // Odrzucenie ich nie jest groźne, ale po cichu wyłącza całą funkcję.
                     "HTTPS://github.com/x/y", "https://GitHub.com/x/y"] {
            XCTAssertNotNil(UpdateChecker.releaseURL(good), "adres poprawny odrzucony: \(good)")
        }
    }

    /// Sufiks napisu to nie to samo, co sufiks nazwy domenowej.
    /// `hasSuffix(".github.com")` przepuszcza host `.github.com` — z pustą etykietą.
    func testUpdateURLComparesDomainLabelsNotStringSuffix() {
        for hostile in ["https://.github.com/x", "https://..github.com/x",
                       "https://github.com./x", "https://evil.test/github.com",
                       "https://notgithub.com/x", "https://xn--github-3va.com/x"] {
            XCTAssertNil(UpdateChecker.releaseURL(hostile), "musi odrzucić: \(hostile)")
        }
    }

    /// Etykieta wersji też przychodzi z sieci i też ląduje w interfejsie.
    func testUpdateTagFromNetworkIsShapedLikeAVersion() {
        for hostile in ["", String(repeating: "9", count: 33), "1.0/../..",
                        "1.0 <script>", "v1.0\n\nDOSTĘPNA AKTUALIZACJA"] {
            XCTAssertNil(UpdateChecker.sanitizedTag(hostile),
                         "etykieta z sieci musi zostać odrzucona: \(hostile)")
        }
        for good in ["v0.4.0", "0.4.0", "0.4.0-beta1", "1.0.0-rc.2"] {
            XCTAssertEqual(UpdateChecker.sanitizedTag(good), good)
        }
    }

    /// ZNALEZISKO: polecenie kopiowane do schowka wstawiało ścieżkę bez cudzysłowów.
    /// Bliźniaczy wiersz dla DerivedData cytował, ten dla katalogów agenta nie —
    /// a `rm -rf /Users/Jan Kowalski/.claude/image-cache/*` kasuje `/Users/Jan`.
    ///
    /// Test nie ogląda napisu, tylko URUCHAMIA go w powłoce na prawdziwych katalogach:
    /// tylko wykonanie dowodzi, że cytowanie działa.
    func testSuggestedCommandDeletesOnlyItsOwnDirectory() throws {
        let base = try makeSandbox()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let fm = FileManager.default

        // Nazwa z każdym znakiem, który w powłoce coś znaczy.
        let nasty = "\(base)/my dir 'with' $quote `and` backtick"
        let bystander = "\(base)/Jan"                     // to, co zjadłby brak cudzysłowów
        try fm.createDirectory(atPath: "\(nasty)/payload", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: bystander, withIntermediateDirectories: true)
        try "nie ruszać".write(toFile: "\(bystander)/wazne.txt", atomically: true, encoding: .utf8)

        let cmd = try XCTUnwrap(DiskScanner.suggestedCleanup(path: nasty, safe: true))
        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = ["-c", cmd]
        sh.standardError = FileHandle.nullDevice
        try sh.run()
        sh.waitUntilExit()

        XCTAssertFalse(fm.fileExists(atPath: "\(nasty)/payload"),
                       "polecenie ma posprzątać swój katalog")
        XCTAssertTrue(fm.fileExists(atPath: "\(bystander)/wazne.txt"),
                      "postronny katalog musi przeżyć — cytowanie jest tu jedyną ochroną")
    }

    /// ZNALEZISKO: obok przycisku, który kasuje TYLKO sesje nietknięte od doby,
    /// leżało polecenie `rm -rf …/*` kasujące wszystko, łącznie z trwającymi.
    /// Dwie sąsiadujące rzeczy w jednym wierszu robiły co innego, a groźniejsza
    /// wyglądała na skrót do bezpiecznej.
    func testNoOneLinerOfferedForScratchpadRoot() {
        XCTAssertTrue(DiskActions.isScratchpadRoot(FileMeasure.scratchpadRoot))
        XCTAssertNil(DiskScanner.suggestedCleanup(path: FileMeasure.scratchpadRoot, safe: true),
                     "nie ma jednolinijkowca odtwarzającego regułę świeżości — więc nie ma żadnego")
        XCTAssertNil(DiskScanner.suggestedCleanup(path: "/tmp/cokolwiek", safe: false),
                     "pozycja niekasowalna nie dostaje polecenia kasującego")
    }

    /// ZNALEZISKO: `isStale` czytał mtime WYŁĄCZNIE katalogu wierzchniego, a na macOS
    /// zapis w głąb nie podbija mtime katalogu nadrzędnego. Sesja pracująca
    /// w podkatalogu swojego scratchpada była klasyfikowana jako porzucona
    /// i kasowana spod działającej pracy. Wystarczyło `mkdir`, żeby ominąć
    /// jedynego strażnika, jakiego ma ta ścieżka.
    func testStaleCheckSeesWritesDeepInTheTree() throws {
        let base = try makeSandbox()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let fm = FileManager.default

        let session = "\(base)/sesja"
        try fm.createDirectory(atPath: "\(session)/deep/deeper", withIntermediateDirectories: true)
        try "aktywna praca".write(toFile: "\(session)/deep/deeper/plik.txt",
                                  atomically: true, encoding: .utf8)
        // Katalog wierzchni cofnięty o rok — dokładnie to, co robi system,
        // gdy sesja pracuje wyłącznie w podkatalogu.
        let longAgo = Date(timeIntervalSinceNow: -365 * 24 * 3600)
        try fm.setAttributes([.modificationDate: longAgo], ofItemAtPath: session)

        XCTAssertEqual(
            (try fm.attributesOfItem(atPath: session)[.modificationDate] as? Date)?
                .timeIntervalSince1970 ?? 0,
            longAgo.timeIntervalSince1970, accuracy: 2.0,
            "warunek testu: mtime katalogu wierzchniego MUSI być stary")
        XCTAssertFalse(DiskActions.isStale(session),
                       "świeży plik w głębi znaczy, że sesja żyje — katalog jest nietykalny")
    }

    /// Przy całej tej ostrożności katalog naprawdę porzucony NADAL ma być kasowany.
    func testStaleCheckStillCatchesAbandonedSession() throws {
        let base = try makeSandbox()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let fm = FileManager.default

        let session = "\(base)/porzucona"
        try fm.createDirectory(atPath: "\(session)/deep", withIntermediateDirectories: true)
        try "stare".write(toFile: "\(session)/deep/plik.txt", atomically: true, encoding: .utf8)

        let longAgo = Date(timeIntervalSinceNow: -365 * 24 * 3600)
        for path in ["\(session)/deep/plik.txt", "\(session)/deep", session] {
            try fm.setAttributes([.modificationDate: longAgo], ofItemAtPath: path)
        }
        XCTAssertTrue(DiskActions.isStale(session),
                      "nic tu nie żyje od roku — to jest dokładnie to, co ma znikać")
    }

    /// ZNALEZISKO: kasowanie dzieci katalogu scratchpadów szło z pominięciem `validate`.
    /// Dzieci nie istnieją w chwili skanu, więc przechodziły obok wszystkich czterech
    /// barier — „cztery bariery" znaczyło co innego na każdej z dwóch ścieżek kasowania.
    func testScratchpadChildrenGetTheSameBarriers() throws {
        let base = try makeSandbox()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let fm = FileManager.default

        let real = "\(base)/prawdziwy"
        try fm.createDirectory(atPath: real, withIntermediateDirectories: true)
        XCTAssertTrue(DiskActions.childIsSafe(real), "zwykły katalog w piaskownicy przechodzi")

        // Dowiązanie na zewnątrz piaskownicy — `/tmp` jest zapisywalny dla wszystkich,
        // więc korzeń scratchpadów da się podstawić.
        let link = "\(base)/dowiazanie"
        try fm.createSymbolicLink(atPath: link, withDestinationPath: NSHomeDirectory())
        XCTAssertFalse(DiskActions.childIsSafe(link), "dowiązania nie ruszamy — nigdy")

        XCTAssertFalse(DiskActions.childIsSafe("/etc/passwd"), "poza piaskownicą = odrzucone")
        XCTAssertFalse(DiskActions.childIsSafe("\(base)/nie-ma-mnie"), "nieistniejące = odrzucone")
    }

    /// Piaskownica testowa wewnątrz dozwolonego korzenia (`/private/tmp/claude-`),
    /// żeby `childIsSafe` był sprawdzany tam, gdzie naprawdę pracuje — ale nigdy
    /// w prawdziwym katalogu scratchpadów użytkownika.
    private func makeSandbox() throws -> String {
        let path = "/private/tmp/claude-\(getuid())-straytests-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    // MARK: - trzy zaległości z przeglądu

    /// ZNALEZISKO: `subtree` budowało listę celów z WSZYSTKICH czytelnych procesów.
    /// `Sampler` filtruje po UID od zawsze, ta ścieżka nie filtrowała wcale — a to ona
    /// wysyła sygnały. `kill` zwróciłby EPERM, więc dziury nie było; był za to kod,
    /// który celuje w cudze procesy i polega na tym, że jądro go powstrzyma.
    func testKillTargetsOnlyOwnProcesses() {
        // launchd (PID 1) należy do roota i jest korzeniem wszystkiego.
        XCTAssertFalse(ProcessActions.isOwnProcess(1), "launchd nie jest nasz")

        let targets = ProcessActions.subtree(of: 1)
        XCTAssertFalse(targets.isEmpty, "z korzenia systemu musi być widać własne procesy")
        XCTAssertFalse(targets.contains { $0.pid == 1 },
                       "korzeń cudzego UID nie ma prawa być celem")
        for target in targets {
            XCTAssertTrue(ProcessActions.isOwnProcess(target.pid),
                          "cel spoza własnego UID: PID \(target.pid)")
        }
    }

    /// Kształt drzewa nadal budujemy z wszystkich procesów — inaczej własny wnuk
    /// wiszący pod cudzym dzieckiem przestałby być osiągalny i przeżyłby ubicie.
    func testSubtreeStillReachesOwnProcessesThroughForeignAncestors() {
        let mine = ProcessActions.subtree(of: 1).map(\.pid)
        XCTAssertTrue(mine.contains(getpid()),
                      "własny proces musi być osiągalny z korzenia systemu mimo cudzych przodków")
    }

    /// Żaden sygnał nie wychodzi do cudzego procesu, także gdy `terminate`
    /// wołane jest wprost, z pominięciem `subtree`.
    func testTerminateRefusesForeignProcesses() {
        XCTAssertFalse(ProcessActions.terminate(pid: 1, graceSeconds: 0.1),
                       "launchd nie jest nasz — sygnał nie ma prawa wyjść")
        // Nie przez `isAlive`: `kill(pid, 0)` zwraca dla cudzego procesu EPERM, nie ESRCH,
        // więc `isAlive` odpowiada „nie żyje" o żywym launchd. To wystarcza tam, gdzie
        // jest używane (wyłącznie własne PID-y sesji), ale nie nadaje się na dowód tutaj.
        XCTAssertTrue(ProcScanner.listPIDs().contains(1), "i faktycznie nie wyszedł")
    }

    /// ZNALEZISKO: znaleziska ubijały się jednym kliknięciem, bez potwierdzenia.
    /// Dla D1 było to uzasadnione, ale nie dla sieroty W UŻYCIU — którą `OrphanDetector`
    /// oznacza jako `.info` WŁAŚNIE dlatego, że ktoś z niej korzysta.
    ///
    /// Test strukturalny: jedynym miejscem w programie, które woła `engine.kill`,
    /// ma być ekran potwierdzenia. Reguła dotyczy kształtu kodu, nie jednej funkcji,
    /// więc sprawdzana jest na kodzie — tak samo jak brak własnych gniazd w binarce.
    func testOnlyTheConfirmationCardCanSendAKill() throws {
        let fm = FileManager.default
        let root = "Sources/Stray"
        try XCTSkipUnless(fm.fileExists(atPath: root), "brak źródeł obok testu")
        var callers: [String] = []
        for case let file as String in fm.enumerator(atPath: root)!
        where file.hasSuffix(".swift") {
            let text = try String(contentsOfFile: "\(root)/\(file)", encoding: .utf8)
            if text.contains("engine.kill(") { callers.append((file as NSString).lastPathComponent) }
        }
        XCTAssertEqual(callers.sorted(), ["KillConfirmCard.swift"],
                       "ubicie wolno wywołać wyłącznie z ekranu potwierdzenia, a woła: \(callers)")
    }

    /// Ekran potwierdzenia musi powiedzieć prawdę o sierocie w użyciu: `reclaimBytes`
    /// wynosi dla niej zero (nie obiecujemy odzysku), ale pamięć znika naprawdę.
    func testKillSubjectTellsTheTruthAboutProcessesInUse() {
        let inUse = finding(detector: .orphan, severity: .info,
                            reclaimBytes: 0, subtreeBytes: 512 * 1_048_576,
                            interruptsWork: true)
        let subject = KillSubject(inUse)
        XCTAssertTrue(subject.interrupts, "sierota w użyciu przerywa czyjąś pracę")
        XCTAssertEqual(subject.subtreeBytes, 512 * 1_048_576,
                       "karta pyta ile ZNIKNIE, nie ile odzyskamy — zero byłoby nieprawdą")
        XCTAssertEqual(subject.warning, L("kill.warn.inuse"))

        let spinner = finding(detector: .spinner, severity: .critical,
                              reclaimBytes: 100, subtreeBytes: 100, interruptsWork: false)
        XCTAssertFalse(KillSubject(spinner).interrupts,
                       "pętla bez postępu nie służy nikomu")
        XCTAssertNil(KillSubject(spinner).warning,
                     "bez żywego źródła i bez użycia nie ma o czym ostrzegać")
    }

    private func finding(detector: DetectorID, severity: Severity,
                         reclaimBytes: UInt64, subtreeBytes: UInt64,
                         interruptsWork: Bool) -> Finding {
        Finding(detector: detector, severity: severity, pid: 424242, title: "next dev :3111",
                summary: "", detail: [], attribution: nil, reclaimBytes: reclaimBytes,
                command: "next dev", startedAt: Date(), descendants: 2,
                subtreeBytes: subtreeBytes, interruptsWork: interruptsWork, source: nil)
    }

    /// ZNALEZISKO (wydajność): `contains` czytał UserDefaults i maskował komendę
    /// przy KAŻDYM znalezisku w KAŻDYM takcie. Pamięć podręczna nie może się przy tym
    /// rozjechać z dyskiem — inaczej „ignoruj" przestanie działać po restarcie.
    func testIgnoreListCacheStaysConsistentWithDisk() {
        let key = "stray.ignoredCommands"
        let backup = UserDefaults.standard.stringArray(forKey: key)
        defer { UserDefaults.standard.set(backup, forKey: key); IgnoreList.invalidate() }
        UserDefaults.standard.removeObject(forKey: key)
        IgnoreList.invalidate()

        IgnoreList.add("node server.js --port 3000")
        XCTAssertTrue(IgnoreList.contains("node server.js --port 3000"),
                      "świeżo dodany wpis musi być widoczny natychmiast")

        // To, co w pamięci, musi być tym, co na dysku — inaczej wybór ginie po restarcie.
        let onDisk = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        XCTAssertEqual(IgnoreList.all(), onDisk)

        IgnoreList.add("python train.py")
        XCTAssertEqual(IgnoreList.all(),
                       Set(UserDefaults.standard.stringArray(forKey: key) ?? []),
                       "drugi zapis też musi trzymać pamięć i dysk razem")
        XCTAssertTrue(IgnoreList.contains("node server.js --port 3000"),
                      "dopisanie drugiego wpisu nie może zgubić pierwszego")
    }
}
