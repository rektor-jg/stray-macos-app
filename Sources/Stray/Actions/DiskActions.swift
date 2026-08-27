import Foundation

enum DiskActionError: LocalizedError {
    case notDeletable(String)
    case outsideSandbox(String)
    case symlink(String)
    case vanished(String)
    case projectCameBack(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notDeletable(let p):    return "\(p): oznaczone jako niebezpieczne do usunięcia"
        case .outsideSandbox(let p):  return "\(p): poza dozwolonymi katalogami"
        case .symlink(let p):         return "\(p): dowiązanie symboliczne — nie ruszamy"
        case .vanished(let p):        return "\(p): już nie istnieje"
        case .projectCameBack(let p): return "\(p): projekt źródłowy znów istnieje"
        case .failed(let p):          return "\(p): system odmówił usunięcia"
        }
    }
}

/// Kasowanie z dysku.
///
/// Najniebezpieczniejszy moduł w całym projekcie: `kill` da się cofnąć restartem procesu,
/// skasowanego katalogu nie da się cofnąć niczym. Stąd cztery bariery, przez które
/// musi przejść każda pozycja, oraz Kosz zamiast `rm` jako domyślna droga.
enum DiskActions {

    /// Ile czasu bez modyfikacji musi minąć, żeby uznać katalog sesji za porzucony.
    ///
    /// Nie jest to ostrożność na zapas: w chwili pisania tego kodu w katalogu scratchpadów
    /// leżał katalog sesji zmodyfikowany 37 minut wcześniej — czyli TRWAJĄCEJ.
    /// Bez tego progu „posprzątaj scratchpady" wywaliłoby katalog roboczy spod aktywnej pracy.
    static let staleAfter: TimeInterval = 24 * 3600

    // MARK: - bariera 1: piaskownica ścieżek

    /// Normalizacja ścieżki do jednej postaci.
    ///
    /// `standardizingPath` zamienia `/private/tmp/...` na `/tmp/...`, ale tylko dla ścieżek,
    /// które istnieją — a `resolvingSymlinksInPath` ma tę samą asymetrię. Prefiks korzenia
    /// nie istnieje jako plik, więc obie funkcje zostawiały go w innej postaci niż ścieżkę
    /// pozycji i piaskownica odrzucała katalog, który sama wskazała jako bezpieczny.
    ///
    /// Dlatego sprowadzamy `/private/tmp` i `/private/var` do postaci krótkiej sami,
    /// deterministycznie i bez pytania systemu plików o cokolwiek.
    static func normalize(_ path: String) -> String {
        var p = (path as NSString).standardizingPath
        for prefix in ["/private/tmp/", "/private/var/", "/private/tmp", "/private/var"]
        where p.hasPrefix(prefix) {
            p = String(p.dropFirst("/private".count))
            break
        }
        return p
    }

    private static var allowedRoots: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            "\(home)/Library/Developer/Xcode/DerivedData/",
            "\(home)/.claude/",
            "\(home)/.codex/",
            "\(home)/.npm/",
            "\(home)/Library/pnpm/",
            "\(home)/.cache/",
            FileMeasure.scratchpadPrefix,
        ].map(normalize)
    }

    /// Wszystkie bariery naraz. Wołane tuż przed usunięciem, nie przy skanie —
    /// raport może mieć kilkanaście minut i świat mógł się w tym czasie zmienić.
    static func validate(_ item: DiskItem) throws {
        let fm = FileManager.default
        let path = normalize(item.path)

        // 1. tylko to, co skaner sam oznaczył jako bezpieczne
        guard item.safeToDelete else { throw DiskActionError.notDeletable(item.displayName) }

        // 2. tylko wewnątrz znanych katalogów — żadnych ścieżek z zewnątrz
        guard allowedRoots.contains(where: { path.hasPrefix($0) }) else {
            throw DiskActionError.outsideSandbox(item.displayName)
        }

        // 3. nigdy przez dowiązanie — inaczej kasujemy cel, nie link
        let attrs = try? fm.attributesOfItem(atPath: path)
        if let type = attrs?[.type] as? FileAttributeType, type == .typeSymbolicLink {
            throw DiskActionError.symlink(item.displayName)
        }
        guard fm.fileExists(atPath: path) else { throw DiskActionError.vanished(item.displayName) }

        // 4. martwy artefakt musi być nadal martwy — projekt mógł wrócić
        //    (odmontowany dysk, przywrócone repo, przełączony worktree)
        if item.category == .deadArtifact {
            if let workspace = FileMeasure.workspacePath(plist: "\(path)/info.plist"),
               fm.fileExists(atPath: workspace) {
                throw DiskActionError.projectCameBack(item.displayName)
            }
        }
    }

    // MARK: - usuwanie

    /// Do Kosza. Droga domyślna, bo odwracalna jednym kliknięciem.
    /// Na tym samym woluminie to zwykła zmiana nazwy, więc działa natychmiast nawet dla 12 GB.
    @discardableResult
    static func trash(_ item: DiskItem) throws -> UInt64 {
        try validate(item)
        return try remove(item) { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    /// Nieodwracalnie. Do wyboru tylko świadomie — miejsce wraca od razu,
    /// bez czekania na opróżnienie Kosza.
    @discardableResult
    static func deletePermanently(_ item: DiskItem) throws -> UInt64 {
        try validate(item)
        return try remove(item) { url in
            try FileManager.default.removeItem(at: url)
        }
    }

    /// Wspólna ścieżka obu trybów. Katalog scratchpadów traktowany osobno:
    /// kasujemy tylko te podkatalogi, których nikt od doby nie tknął.
    private static func remove(_ item: DiskItem,
                               using operation: (URL) throws -> Void) throws -> UInt64 {
        if isScratchpadRoot(item.path) {
            return try removeStaleChildren(of: item.path, using: operation)
        }
        let url = URL(fileURLWithPath: item.path)
        do { try operation(url) } catch { throw DiskActionError.failed(item.displayName) }
        return item.bytes
    }

    static func isScratchpadRoot(_ path: String) -> Bool {
        let normalized = normalize(path)
        let prefix = normalize(FileMeasure.scratchpadPrefix)
        guard normalized.hasPrefix(prefix) else { return false }
        return !normalized.dropFirst(prefix.count).contains("/")
    }

    /// Zwraca bajty faktycznie zwolnione — a nie te, które obiecywał raport.
    private static func removeStaleChildren(of root: String,
                                            using operation: (URL) throws -> Void) throws -> UInt64 {
        let fm = FileManager.default
        var freed: UInt64 = 0
        for child in (try? fm.contentsOfDirectory(atPath: root)) ?? [] {
            let path = "\(root)/\(child)"
            guard childIsSafe(path) else { continue }
            guard isStale(path) else { continue }   // aktywna sesja zostaje nietknięta
            let size = (FileMeasure.size(path) ?? 0)
            do {
                try operation(URL(fileURLWithPath: path))
                freed += size
            } catch { continue }                    // jedna oporna pozycja nie przerywa reszty
        }
        return freed
    }

    /// Czy katalog jest porzucony — liczone z NAJŚWIEŻSZEGO mtime w całym poddrzewie.
    ///
    /// Sam mtime katalogu wierzchniego nie wystarcza i nie jest to subtelność:
    /// na macOS zapis w głąb (`sesja/podkatalog/plik`) NIE podbija mtime katalogu
    /// nadrzędnego. Zmierzone — katalog z plikiem zapisanym przed sekundą potrafi
    /// nadal mieć mtime sprzed roku:
    ///
    ///     2025-01-01 00:00:00  sesja
    ///     2026-08-27 13:19:26  sesja/deep/deeper/plik.txt
    ///
    /// Sesja pracująca w podkatalogu swojego scratchpada była przez to klasyfikowana
    /// jako porzucona i kasowana spod działającej pracy — czyli dokładnie ten skutek,
    /// przed którym `staleAfter` miał bronić. Wystarczyło `mkdir`, żeby go ominąć.
    ///
    /// Obchód przerywa się na PIERWSZYM świeżym wpisie, więc dla żywej sesji jest tani;
    /// pełne przejście płacimy tylko za katalog, który i tak zaraz zniknie.
    static func isStale(_ path: String, now: Date = Date()) -> Bool {
        let cutoff = now.addingTimeInterval(-staleAfter)
        // Brak odczytu = brak zgody na kasowanie. Domyślna odpowiedź jest zachowawcza.
        guard let own = modificationDate(path), own < cutoff else { return false }

        let fm = FileManager.default
        guard let walker = fm.enumerator(at: URL(fileURLWithPath: path),
                                         includingPropertiesForKeys: [.contentModificationDateKey],
                                         options: []) else { return true }
        for case let url as URL in walker {
            guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate else { continue }
            if modified >= cutoff { return false }
        }
        return true
    }

    /// `attributesOfItem` nie podąża za dowiązaniem, więc dla linku dostajemy jego
    /// własny mtime — a nie mtime celu, który może leżeć zupełnie gdzie indziej.
    private static func modificationDate(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    /// Ile z danej pozycji da się realnie usunąć — dla scratchpadów to tylko część.
    ///
    /// Filtry MUSZĄ być te same, co w `removeStaleChildren`. Gdyby się rozjechały,
    /// program obiecywałby na przycisku liczbę, której nie jest w stanie dowieźć.
    static func deletableBytes(_ item: DiskItem) -> UInt64 {
        guard isScratchpadRoot(item.path) else { return item.bytes }
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: item.path)) ?? [])
            .map { "\(item.path)/\($0)" }
            .filter { childIsSafe($0) && isStale($0) }
            .reduce(UInt64(0)) { $0 + (FileMeasure.size($1) ?? 0) }
    }

    // MARK: - pomocnicze

    /// Bariery 2 i 3 dla POJEDYNCZEGO dziecka katalogu scratchpadów.
    ///
    /// `validate` dotyczy pozycji z raportu. Dzieci nie istnieją w chwili skanu —
    /// powstają dopiero tutaj, tuż przed usunięciem — więc przechodziły obok
    /// wszystkich czterech barier. „Cztery bariery" znaczyło co innego na każdej
    /// z dwóch ścieżek kasowania, a to jest różnica, której nikt by nie zauważył:
    /// obie wyglądają tak samo z zewnątrz.
    ///
    /// Katalog `/tmp` jest zapisywalny dla wszystkich (sticky bit), więc korzeń
    /// scratchpadów da się podstawić, zanim powstanie ten prawdziwy.
    static func childIsSafe(_ path: String) -> Bool {
        let normalized = normalize(path)
        guard allowedRoots.contains(where: { normalized.hasPrefix($0) }) else { return false }
        guard let type = (try? FileManager.default.attributesOfItem(atPath: normalized))?[.type]
                as? FileAttributeType else { return false }
        return type != .typeSymbolicLink
    }

    /// Ścieżka wstawiona do polecenia powłoki — do SKOPIOWANIA przez człowieka,
    /// nigdy do wykonania przez program.
    ///
    /// Bliźniaczy wiersz dla DerivedData cytował, ten dla katalogów agenta nie —
    /// a niecytowane `rm -rf /Users/Jan Kowalski/.claude/image-cache/*` kasuje
    /// `/Users/Jan`. Apostrof pojedynczy wyłącza w powłoce WSZYSTKO: spacje, `$`,
    /// odwrotny apostrof, ukośnik. Jedyne, czego nie da się w nim zapisać, to on sam,
    /// stąd klasyczne domknij-ucieknij-otwórz.
    static func shellQuoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
