import Foundation

/// Co dokładnie zniknie po naciśnięciu „Ubij" — jedno wejście dla ekranu potwierdzenia.
///
/// Powstało, bo potwierdzenie miała TYLKO lista śledzonych. Znaleziska ubijały się jednym
/// kliknięciem, z uzasadnieniem, że obok stoi powód — i dla D1 to jest prawda. Nie obejmuje
/// jednak przypadku, w którym powodem jest sierota Z NAWIĄZANYMI POŁĄCZENIAMI: `OrphanDetector`
/// obniża jej wagę do `.info` właśnie dlatego, że coś z niej korzysta, a mimo to przycisk
/// obok kasował ją bez pytania. Najgroźniejsze kliknięcie w programie było jedynym,
/// które nie pytało o zdanie.
///
/// Typ jest wspólny celowo. Dwie karty potwierdzenia rozjechałyby się przy pierwszej
/// zmianie treści ostrzeżenia, a obie wyglądałyby wiarygodnie.
struct KillSubject: Identifiable {
    enum Origin {
        case tracked(TrackedProcess.Kind)
        case finding(DetectorID)
    }

    let pid: Int32
    let title: String
    let startedAt: Date
    let descendants: Int
    /// Pamięć CAŁEGO poddrzewa — nie `reclaimBytes`.
    ///
    /// Dla sieroty „w użyciu" `reclaimBytes` wynosi zero i jest to poprawne: nie obiecujemy
    /// odzysku z procesu, którego ktoś używa. Ekran potwierdzenia odpowiada jednak
    /// na inne pytanie — ile pamięci ZNIKNIE — a tam zero byłoby zwyczajnie nieprawdą.
    let subtreeBytes: UInt64
    let source: SessionSource?
    let origin: Origin
    /// Czy ubicie przerywa pracę, którą ktoś właśnie wykonuje.
    let interrupts: Bool

    var id: Int32 { pid }

    var kindLabel: String {
        switch origin {
        case .tracked(let kind):     return kind.label
        case .finding(let detector): return detector.label
        }
    }

    init(_ process: TrackedProcess) {
        pid = process.pid
        title = process.title
        startedAt = process.startedAt
        descendants = process.descendants
        subtreeBytes = process.subtreeBytes
        source = process.source
        origin = .tracked(process.kind)
        switch process.kind {
        case .cliSession, .desktopApp:              interrupts = true
        case .helper, .descendant, .unattributed:   interrupts = false
        }
    }

    init(_ finding: Finding) {
        pid = finding.pid
        title = finding.title
        startedAt = finding.startedAt
        descendants = finding.descendants
        subtreeBytes = finding.subtreeBytes
        source = finding.source
        origin = .finding(finding.detector)
        interrupts = finding.interruptsWork
    }

    /// Ostrzeżenie kalibrowane do tego, co ubijamy. Jedno ogólne „czy na pewno?"
    /// zostaje zignorowane po trzecim razie.
    var warning: String? {
        switch origin {
        case .tracked(let kind):
            switch kind {
            case .cliSession:   return L("kill.warn.cli", source?.label ?? title)
            case .desktopApp:   return L("kill.warn.desktop")
            case .helper:       return L("kill.warn.helper")
            case .unattributed: return L("kill.warn.unattributed")
            case .descendant:   return respawnWarning
            }
        case .finding:
            // „W użyciu" bije wszystko inne: to jedyny wariant, w którym ubijamy coś,
            // co w tej chwili komuś służy.
            if interrupts { return L("kill.warn.inuse") }
            return respawnWarning
        }
    }

    /// Sesja-rodzic, która nadal żyje, po prostu uruchomi to ponownie —
    /// ubicie potomka bez zatrzymania źródła jest sprzątaniem pod dywan.
    private var respawnWarning: String? {
        guard let source, source.alive else { return nil }
        return L("kill.warn.respawn", source.label)
    }
}
