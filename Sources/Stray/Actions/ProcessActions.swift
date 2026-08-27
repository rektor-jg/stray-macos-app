import Darwin
import Foundation

enum ProcessActions {

    /// Ubija CAŁE poddrzewo, od liści w górę.
    ///
    /// Ubicie samego korzenia (`npm`) zostawiłoby działającego wnuka (`next-server`)
    /// z jego 531 MB — i osierociłoby go jeszcze bardziej niż był.
    /// Drzewo liczymy na świeżo, bo od ostatniej próbki mogło się zmienić.
    @discardableResult
    static func terminateTree(pid: Int32, expectedStart: Date? = nil,
                              graceSeconds: TimeInterval = 5.0) -> Int {
        // Strażnik recyklingu PID-u: między skanem a kliknięciem proces mógł umrzeć,
        // a jądro mogło nadać ten sam numer czemuś zupełnie innemu.
        // Czas startu jest niepodrabialny w praktyce i kosztuje jeden syscall.
        if let expectedStart, !startMatches(pid: pid, expected: expectedStart) { return 0 }
        let targets = subtree(of: pid)
        var killed = 0
        // od liści do korzenia — inaczej rodzic zdąży osierocić dzieci
        for target in targets.reversed()
        where terminate(pid: target.pid, expectedStart: target.startedAt,
                        graceSeconds: graceSeconds) {
            killed += 1
        }
        return killed
    }

    /// Cel ubicia: numer PID RAZEM z czasem startu, który go jednoznacznie identyfikuje.
    ///
    /// Sam PID nie jest adresem. Między zbudowaniem drzewa a sygnałem do ostatniego
    /// liścia mija do `graceSeconds` × liczba procesów — przy kilkunastu procesach
    /// kilkadziesiąt sekund. Jądro może w tym czasie nadać zwolniony numer
    /// czemuś zupełnie innemu.
    struct Target: Sendable, Equatable {
        let pid: Int32
        let startedAt: Date
    }

    /// Czy proces o tym PID-zie to nadal ten sam proces, który widzieliśmy przy skanie.
    static func startMatches(pid: Int32, expected: Date, tolerance: TimeInterval = 1.5) -> Bool {
        guard let (_, _, _, _, started) = ProcScanner.sample(pid, at: Date()) else { return false }
        return abs(started.timeIntervalSince(expected)) < tolerance
    }

    /// Korzeń + wszyscy potomkowie, w kolejności od korzenia w dół.
    ///
    /// Czas startu bierzemy tu za darmo — `sample` i tak jest wołane dla każdego PID-u,
    /// żeby odczytać `ppid`. Bez niego lista celów byłaby listą samych numerów,
    /// a numer bez czasu startu nie identyfikuje procesu.
    static func subtree(of root: Int32) -> [Target] {
        var children: [Int32: [Int32]] = [:]
        var startedAt: [Int32: Date] = [:]
        let ownUID = getuid()
        for pid in ProcScanner.listPIDs() {
            guard let (metrics, uid, _, _, started) = ProcScanner.sample(pid, at: Date())
            else { continue }
            // Kształt drzewa budujemy z WSZYSTKICH widocznych procesów. Odsianie cudzych
            // już tutaj urwałoby gałąź: własny wnuk wiszący pod cudzym dzieckiem
            // przestałby być osiągalny z korzenia i przeżyłby ubicie poddrzewa.
            children[metrics.ppid, default: []].append(pid)
            // CELEM może być wyłącznie proces własnego UID. Czas startu jest jedynym,
            // co czyni PID adresem, więc jego brak wypisuje proces z listy celów —
            // ten sam mechanizm, który odsiewa procesy nieczytelne.
            //
            // `kill` i tak zwróciłby EPERM, więc to nie jest łatanie dziury:
            // to zawężenie tego, w co ten kod w ogóle CELUJE. `Sampler` filtruje
            // po UID od zawsze; tutaj tego filtra po prostu nie było.
            if uid == ownUID { startedAt[pid] = started }
        }
        var order: [Int32] = [root]
        var frontier = children[root] ?? []
        var depth = 0
        while !frontier.isEmpty && depth < 12 {
            order.append(contentsOf: frontier)
            frontier = frontier.flatMap { children[$0] ?? [] }
            depth += 1
        }
        // Proces, którego nie udało się spróbkować, wypada z listy: skoro nie da się
        // odczytać jego czasu startu, nie da się go bezpiecznie zaadresować.
        return order.compactMap { pid in startedAt[pid].map { Target(pid: pid, startedAt: $0) } }
    }

    /// Grzecznie, potem stanowczo. Działa bez roota na procesach własnego UID.
    ///
    /// Czas startu sprawdzamy PRZED KAŻDYM sygnałem, nie raz na całe drzewo.
    /// Drugie sprawdzenie, tuż przed SIGKILL, pilnuje najostrzejszego przypadku:
    /// cel umarł sekundę po SIGTERM, a pod jego numerem stoi już czyjś nowy proces.
    /// Pętla niżej pyta tylko „czy ten numer żyje" — na numerze po recyklingu
    /// odpowiedź brzmi „tak", i bez tej bramki SIGKILL poleciałby w postronnego.
    @discardableResult
    static func terminate(pid: Int32, expectedStart: Date? = nil,
                          graceSeconds: TimeInterval = 5.0) -> Bool {
        // Ostatnia bramka przed sygnałem — i jedyna, przez którą przechodzi KAŻDY sygnał
        // w tym programie. `subtree` odsiewa cudze procesy z listy celów, ale `terminate`
        // bywa wołane też wprost, więc gwarancja musi stać tutaj, a nie piętro wyżej.
        guard isOwnProcess(pid) else { return false }
        if let expectedStart, !startMatches(pid: pid, expected: expectedStart) { return false }
        guard kill(pid, SIGTERM) == 0 else { return false }
        let deadline = Date().addingTimeInterval(graceSeconds)
        while Date() < deadline {
            if kill(pid, 0) != 0 { return true }   // już nie żyje
            usleep(200_000)
        }
        // Nasz cel zniknął, a numer przejął ktoś inny — zadanie wykonane, sygnału nie ma.
        if let expectedStart, !startMatches(pid: pid, expected: expectedStart) { return true }
        return kill(pid, SIGKILL) == 0
    }

    static func isAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

    /// Czy ten proces należy do nas. `nil` z `sample` (proces cudzy albo nieczytelny)
    /// znaczy „nie" — brak odpowiedzi nigdy nie jest zgodą.
    static func isOwnProcess(_ pid: Int32) -> Bool {
        guard let sampled = ProcScanner.sample(pid, at: Date()) else { return false }
        return sampled.1 == getuid()
    }

    /// Diagnoza on-demand: /usr/bin/sample nie wymaga uprawnień dla własnego UID.
    /// To jest wyróżnik produktu — przeskok z "coś zżera CPU" na "utknęło w silniku regexa".
    static func sampleStack(pid: Int32, seconds: Int = 2) -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        task.arguments = ["\(pid)", "\(seconds)", "-mayDie"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return String(data: data, encoding: .utf8)
    }

    /// Tłumaczy ramki stosu na przyczynę po ludzku.
    /// Lista rośnie z doświadczeniem — pierwszy wpis pochodzi z incydentu,
    /// który dał początek temu projektowi.
    static func explain(stack: String) -> String? {
        let signatures: [(needle: String, meaning: String)] = [
            ("sre_match",        "silnik regex — prawdopodobny catastrophic backtracking"),
            ("_sre",             "silnik regex — prawdopodobny catastrophic backtracking"),
            ("RegExp",           "silnik regex JS — prawdopodobny catastrophic backtracking"),
            ("malloc",           "intensywna alokacja pamięci"),
            ("gc_collect",       "pętla garbage collectora"),
            ("__psynch_cvwait",  "czeka na muteks — możliwy zakleszczony wątek"),
            ("read",             "czeka na I/O"),
            ("json",             "parsowanie JSON — możliwe ogromne wejście"),
        ]
        for s in signatures where stack.containsLiteral(s.needle) { return s.meaning }
        return nil
    }

    /// Raport do wklejenia agentowi, który ten kod napisał.
    static func report(for finding: Finding, stack: String? = nil) -> String {
        var lines = [
            "## Stray — \(finding.detector.label) (\(finding.detector.rawValue))",
            "",
            "**\(finding.title)** · PID \(finding.pid)",
            finding.summary,
            "",
        ]
        lines += finding.detail.map { "- \($0)" }
        if let a = finding.attribution { lines += ["", "Pochodzenie: \(a)"] }
        lines += ["", "```", SecretMasker.mask(finding.command), "```"]

        if let stack {
            if let why = explain(stack: stack) {
                lines += ["", "**Diagnoza:** \(why)"]
            }
            let head = stack.split(separator: "\n").prefix(40).joined(separator: "\n")
            lines += ["", "<details><summary>stos (sample)</summary>", "", "```",
                      SecretMasker.mask(head), "```", "</details>"]
        }
        return lines.joined(separator: "\n")
    }
}

/// Linie poleceń procesów regularnie zawierają klucze API i tokeny.
/// Stray je czyta, więc nie wolno mu ich oddać do schowka w czystej postaci.
enum SecretMasker {
    /// Wzorce celowo LINIOWE — bez zagnieżdżonych kwantyfikatorów.
    /// Byłoby żenujące, gdyby narzędzie do wykrywania catastrophic backtrackingu
    /// samo się na nim zawiesiło.
    /// Prefiksy tokenów o rozpoznawalnym kształcie.
    private static let prefixes = [
        "sk-", "sk_live_", "sk_test_", "ghp_", "gho_", "ghu_", "ghs_", "ghr_",
        "github_pat_", "glpat-", "AKIA", "ASIA", "xoxb-", "xoxp-", "xoxa-", "xapp-",
        "AIza", "ya29.", "npm_", "hf_", "dop_v1_", "shpat_", "SG.", "rk_live_",
    ]

    /// Nazwy parametrów, po których idzie sekret bez własnego prefiksu.
    /// Obie formy — z `=` i ze spacją — bo obie są w codziennym użyciu.
    private static let keywords = [
        "Bearer ", "--token=", "--token ", "--api-key=", "--api-key ", "--apikey=",
        "--secret=", "--secret ", "--password=", "--password ", "--auth=",
        "--hf-token ", "--access-token=", "--access-token ",
        "TOKEN=", "SECRET=", "API_KEY=", "APIKEY=", "PASSWORD=", "ACCESS_TOKEN=",
    ]

    static func mask(_ text: String) -> String {
        var out = text
        for prefix in prefixes { out = maskAfter(prefix, in: out) }
        for keyword in keywords { out = maskAfter(keyword, in: out) }
        return out
    }

    /// Skanowanie znak po znaku — złożoność liniowa, zero backtrackingu.
    private static func maskAfter(_ prefix: String, in text: String) -> String {
        guard text.containsLiteral(prefix) else { return text }
        var result = ""
        var rest = Substring(text)
        while let range = rest.range(of: prefix, options: .literal) {
            result += rest[rest.startIndex..<range.upperBound]
            var idx = range.upperBound
            var consumed = 0
            while idx < rest.endIndex, isTokenChar(rest[idx]) { idx = rest.index(after: idx); consumed += 1 }
            if consumed >= 8 { result += "…[zamaskowane]" } else { result += rest[range.upperBound..<idx] }
            rest = rest[idx...]
        }
        return result + rest
    }

    private static func isTokenChar(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "_" || c == "-" || c == "."
    }
}
