import Foundation

/// Bieżący ślad AI w systemie — stan na teraz.
struct LiveFootprint: Sendable {
    var agentProcesses: Int = 0        // same binarki agentów (wszystkie rodzaje)
    var cliSessions: Int = 0           // realne sesje w terminalu — to one zostawiają sieroty
    var desktopProcesses: Int = 0      // aplikacja desktopowa i jej procesy pomocnicze
    var helperProcesses: Int = 0       // mostki, XPC, crashpad
    var descendantProcesses: Int = 0   // ich żywe poddrzewa
    var unattributed: Int = 0          // sieroty sprzed startu Stray — pochodzenia nie znamy
    var cpuPercent: Double = 0
    var rssBytes: UInt64 = 0
    var unattributedRSSBytes: UInt64 = 0

    var totalProcesses: Int { agentProcesses + descendantProcesses }
}

/// Jeden proces na liście śledzonych — zawartość zakładki „Procesy" poniżej znalezisk.
///
/// Powstaje w księdze, a nie obok niej, bo na pytanie „czy to jest AI" musi w programie
/// odpowiadać jedno miejsce. Druga, równoległa klasyfikacja rozjechałaby się z liczbami
/// na Przeglądzie przy pierwszej zmianie reguł — i nikt by tego nie zauważył,
/// bo obie wyglądałyby wiarygodnie.
struct TrackedProcess: Identifiable, Sendable {
    enum Kind: Sendable {
        case cliSession, desktopApp, helper, descendant, unattributed

        var label: String {
            switch self {
            case .cliSession:    return L("proc.kind.cli")
            case .desktopApp:    return L("proc.kind.desktop")
            case .helper:        return L("proc.kind.helper")
            case .descendant:    return L("proc.kind.descendant")
            case .unattributed:  return L("proc.kind.unattributed")
            }
        }
    }

    let pid: Int32
    let title: String
    let kind: Kind
    /// Dokładnie te bajty, które księga doliczyła do sumy na Przeglądzie: własny RSS
    /// dla procesów AI, RSS poddrzewa dla nieprzypisanych sierot. Dzięki temu wiersze
    /// sumują się do liczby pokazanej piętro wyżej, zamiast być trzecią wersją prawdy.
    let rssBytes: UInt64
    let cpuPercent: Double
    let source: SessionSource?

    /// Czas startu — strażnik recyklingu PID-u przy ubijaniu.
    ///
    /// Między próbką a kliknięciem proces mógł umrzeć, a jądro nadać ten sam numer
    /// czemuś zupełnie innemu. Bez tego pola ubijanie z listy byłoby ubijaniem
    /// czegokolwiek, co akurat ma ten PID.
    let startedAt: Date
    /// Poddrzewo, bo `terminateTree` ubija KORZEŃ RAZEM Z POTOMKAMI.
    /// Ekran potwierdzenia musi pokazać to, co naprawdę zniknie, a nie sam korzeń.
    let descendants: Int
    let subtreeBytes: UInt64

    var id: Int32 { pid }
}

/// Dzienne podsumowanie. Trzymane na dysku, bo sesje agentów przychodzą i odchodzą,
/// a pytanie „ile mnie to dziś kosztowało" ma sens tylko z pamięcią dłuższą niż jedna sesja.
struct DailyFootprint: Codable, Sendable {
    var day: String
    var cpuSeconds: Double = 0
    var peakRSSBytes: UInt64 = 0
    var maxProcesses: Int = 0
    var killedProcesses: Int = 0
    var reclaimedBytes: UInt64 = 0
    var reclaimedDiskBytes: UInt64 = 0

    /// Ile sekund tego dnia Stray FAKTYCZNIE obserwował system.
    ///
    /// Bez tego pola interfejs pisał „narastająco od północy", co jest nieprawdą,
    /// jeśli aplikacja wstała o osiemnastej. Narzędzie, które twierdzi, że AI zjadło
    /// dziś 0,2 h CPU, przemilczając, że patrzyło przez dziesięć minut, wprowadza
    /// w błąd dokładnie tak samo jak zawyżona liczba.
    var observedSeconds: Double = 0

    var cpuHours: Double { cpuSeconds / 3600 }

    /// Jaka część doby jest realnie objęta pomiarem.
    var coverage: Double {
        let elapsed = Date().timeIntervalSince(Calendar.current.startOfDay(for: Date()))
        return elapsed > 0 ? min(1, observedSeconds / elapsed) : 0
    }

    init(day: String) { self.day = day }

    /// Ręczne dekodowanie, bo `reclaimedDiskBytes` doszło później,
    /// a na dysku leżą już pliki bez tego klucza.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        day = try c.decode(String.self, forKey: .day)
        cpuSeconds = try c.decodeIfPresent(Double.self, forKey: .cpuSeconds) ?? 0
        peakRSSBytes = try c.decodeIfPresent(UInt64.self, forKey: .peakRSSBytes) ?? 0
        maxProcesses = try c.decodeIfPresent(Int.self, forKey: .maxProcesses) ?? 0
        killedProcesses = try c.decodeIfPresent(Int.self, forKey: .killedProcesses) ?? 0
        reclaimedBytes = try c.decodeIfPresent(UInt64.self, forKey: .reclaimedBytes) ?? 0
        reclaimedDiskBytes = try c.decodeIfPresent(UInt64.self, forKey: .reclaimedDiskBytes) ?? 0
        observedSeconds = try c.decodeIfPresent(Double.self, forKey: .observedSeconds) ?? 0
    }
}

/// Księga śladu AI. Akumuluje przyrosty czasu CPU procesów przypisanych do agentów.
///
/// Uwaga metodologiczna: liczymy WYŁĄCZNIE procesy, których pochodzenie znamy —
/// binarki agentów i ich potomków z zapisaną linią przodków. Procesy, które osierociały
/// przed startem Stray, lądują w osobnym worku „nieprzypisane" i nigdy nie są doliczane
/// do śladu AI. Zawyżona liczba byłaby gorsza niż jej brak.
final class FootprintLedger {
    private(set) var today: DailyFootprint
    private(set) var live = LiveFootprint()
    /// Ostatnia migawka śledzonych procesów, posortowana po pamięci.
    private(set) var tracked: [TrackedProcess] = []
    private var history: [String: DailyFootprint]
    private var lastCPU: [Int32: UInt64] = [:]
    private var ticksSinceSave = 0

    /// Pamięć podręczna etykiet — nazwy skróconej i sesji-źródła.
    ///
    /// `Titles.source` robi dwa syscalle na proces (czy sesja żyje, na jakim terminalu),
    /// a lista przelicza się co 3 s. ZMIERZONE: przy 15 procesach AI kosztowało to
    /// +4,2 ms na takt — więcej niż cały skan 500 procesów (3,3 → 7,5 ms).
    ///
    /// „claude · ttys003" nie zmienia się między taktami, więc odświeżamy raz na 30 s.
    /// Ścieżka znalezisk NIE korzysta z tego cache'u i liczy źródło na świeżo,
    /// więc opóźnienie dotyczy wyłącznie etykiety, nigdy alarmu.
    private struct Labels { let title: String; let source: SessionSource? }
    private var labels: [Int32: Labels] = [:]
    private var labelTicks = 0
    private static let labelRefreshTicks = 10
    private let ownPID = getpid()
    private let url: URL

    init() {
        let dir = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Stray", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("footprint.json")

        let loaded = (try? Data(contentsOf: url))
            .flatMap { try? JSONDecoder().decode([String: DailyFootprint].self, from: $0) } ?? [:]
        history = loaded
        let key = Self.dayKey()
        today = loaded[key] ?? DailyFootprint(day: key)
    }

    static func dayKey(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    /// Wywoływane po każdej próbce.
    func record(windows: [ProcWindow]) {
        var snapshot = LiveFootprint()
        var list: [TrackedProcess] = []

        labelTicks += 1
        if labelTicks >= Self.labelRefreshTicks {
            labels.removeAll(keepingCapacity: true)
            labelTicks = 0
        }

        for w in windows {
            // Stray nigdy nie wlicza się do śladu AI, który mierzy.
            //
            // Uruchomiony z terminala agenta dziedziczy `CLAUDECODE` jak każdy inny
            // potomek i był liczony jako proces AI — czyli doliczał własne ~80 MB
            // do cudzego rachunku. Własny koszt ma osobne, uczciwsze miejsce: stopkę.
            guard w.meta.pid != ownPID else { continue }

            let isAgent = AgentSignatures.isAgent(name: w.meta.name, command: w.meta.command)
            let isDescendant = w.meta.agentEnv != nil || w.meta.agentSession != nil

            guard isAgent || isDescendant else {
                // Sierota bez znanego rodzica — osobny worek, nigdy nie doliczana do AI.
                if w.isOrphan && ProcessRules.isDevTool(w.meta.command)
                    && !ProcessRules.isGUIApp(w.meta.command) {
                    snapshot.unattributed += 1
                    snapshot.unattributedRSSBytes += w.subtreeRSS
                    list.append(entry(w, kind: .unattributed, rss: w.subtreeRSS))
                }
                continue
            }

            let kind: TrackedProcess.Kind
            if isAgent {
                snapshot.agentProcesses += 1
                switch AgentSignatures.kind(name: w.meta.name, command: w.meta.command, tty: w.meta.tty) {
                case .cliSession: snapshot.cliSessions += 1;   kind = .cliSession
                case .desktopApp: snapshot.desktopProcesses += 1; kind = .desktopApp
                case .helper, .none: snapshot.helperProcesses += 1; kind = .helper
                }
            } else {
                snapshot.descendantProcesses += 1
                kind = .descendant
            }
            // Przegląd i CLI opisują tę liczbę jako „TERAZ", więc musi być liczona
            // z ostatniej próbki, a nie uśredniana po sześciu minutach historii.
            snapshot.cpuPercent += w.recentCPUPercent
            snapshot.rssBytes += w.latest?.rss ?? 0
            list.append(entry(w, kind: kind, rss: w.latest?.rss ?? 0))

            // przyrost czasu CPU od ostatniej próbki
            if let now = w.latest?.cpuNanos {
                if let before = lastCPU[w.meta.pid], now >= before {
                    today.cpuSeconds += Double(now - before) / 1_000_000_000
                }
                lastCPU[w.meta.pid] = now
            }
        }

        // sprzątanie po procesach, których już nie ma
        let alive = Set(windows.map(\.meta.pid))
        lastCPU = lastCPU.filter { alive.contains($0.key) }

        today.observedSeconds += Sampler.interval
        ticksSinceSave += 1
        if ticksSinceSave >= 20 { save(); ticksSinceSave = 0 }   // ~co minutę

        today.peakRSSBytes = max(today.peakRSSBytes, snapshot.rssBytes)
        today.maxProcesses = max(today.maxProcesses, snapshot.totalProcesses)
        live = snapshot
        // Największy konsument na górze — jedyny porządek, w którym lista
        // odpowiada na pytanie „co wyłączyć najpierw".
        tracked = list.sorted { $0.rssBytes > $1.rssBytes }
        rolloverIfNeeded()
    }

    private func entry(_ w: ProcWindow, kind: TrackedProcess.Kind, rss: UInt64) -> TrackedProcess {
        let label = labels[w.meta.pid] ?? {
            let fresh = Labels(title: Titles.short(for: w.meta), source: Titles.source(for: w.meta))
            labels[w.meta.pid] = fresh
            return fresh
        }()
        return TrackedProcess(
            pid: w.meta.pid,
            title: label.title,
            kind: kind,
            rssBytes: rss,
            cpuPercent: w.recentCPUPercent,
            source: label.source,
            startedAt: w.meta.startedAt,
            descendants: w.descendants.count,
            subtreeBytes: w.subtreeRSS
        )
    }

    func recordDiskCleanup(freed: UInt64) {
        today.reclaimedDiskBytes += freed
        save()
    }

    func recordKill(reclaimed: UInt64) {
        today.killedProcesses += 1
        today.reclaimedBytes += reclaimed
        save()
    }

    /// Ostatnie `days` dni, od najnowszego.
    func recent(days: Int = 7) -> [DailyFootprint] {
        var all = history
        all[today.day] = today
        return all.values.sorted { $0.day > $1.day }.prefix(days).map { $0 }
    }

    var weekCPUHours: Double { recent(days: 7).reduce(0) { $0 + $1.cpuHours } }
    var weekReclaimed: UInt64 { recent(days: 7).reduce(0) { $0 + $1.reclaimedBytes } }

    private func rolloverIfNeeded() {
        let key = Self.dayKey()
        guard key != today.day else { return }
        history[today.day] = today
        today = DailyFootprint(day: key)
        save()
    }

    func save() {
        var all = history
        all[today.day] = today
        // trzymamy 90 dni, żeby plik nie puchł bez końca
        let keep = all.keys.sorted().suffix(90)
        all = all.filter { keep.contains($0.key) }
        history = all.filter { $0.key != today.day }
        try? JSONEncoder().encode(all).write(to: url, options: .atomic)
    }
}
