import Foundation

/// Procesy, o które użytkownik prosił, żeby więcej nie pytać.
///
/// Trwałe między uruchomieniami, więc zapis idzie na dysk — i właśnie dlatego
/// odcisk jest maskowany PRZED zapisaniem. Bez tego `--token=ghp_…` z linii poleceń
/// zostawałby w pliku plist w jawnej postaci na zawsze.
enum IgnoreList {

    private static let defaultsKey = "stray.ignoredCommands"

    /// Odciski trzymane w pamięci.
    ///
    /// `Policy.filter` woła `contains` dla KAŻDEGO znaleziska w KAŻDYM takcie, a każde
    /// wywołanie budowało `Set` od nowa z `UserDefaults` i przepuszczało linię poleceń
    /// przez 44 wzorce maskowania. ZMIERZONE: 0,075 ms na wywołanie — przy dziesięciu
    /// znaleziskach 0,025% rdzenia, czyli prawie cały budżet, którym stopka chwali się
    /// jako kosztem własnym CAŁEJ aplikacji. Lista zmienia się wyłącznie przez `add`,
    /// więc odczyt z dysku przy każdym takcie nie kupował niczego.
    private static let lock = NSLock()
    private static var cache: Set<String>?

    static func all() -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        if let cache { return cache }
        let fresh = Set(UserDefaults.standard.stringArray(forKey: defaultsKey) ?? [])
        cache = fresh
        return fresh
    }

    static func add(_ command: String) {
        var current = all()
        current.insert(fingerprint(command))
        lock.lock()
        UserDefaults.standard.set(Array(current), forKey: defaultsKey)
        cache = current            // zapis i pamięć podręczna zmieniają się razem
        lock.unlock()
    }

    /// Wyrzuca pamięć podręczną. Potrzebne tam, gdzie `UserDefaults` zmienia się
    /// z pominięciem `add` — czyli w testach.
    static func invalidate() {
        lock.lock(); cache = nil; lock.unlock()
    }

    static func contains(_ command: String) -> Bool {
        all().contains(fingerprint(command))
    }

    /// Odcisk odporny na zmianę PID-a i ścieżek tymczasowych — inaczej "ignoruj ten proces"
    /// przestawałoby działać po każdym restarcie serwera.
    ///
    /// Maskowanie PRZED zapisem jest tu obowiązkowe, nie kosmetyczne: ta wartość ląduje
    /// w UserDefaults, czyli w pliku plist na dysku, który przeżywa aplikację i którego
    /// użytkownik nigdy nie ogląda. Bez tego `--token=ghp_…` z linii poleceń zostawałby
    /// tam w jawnej postaci na zawsze.
    ///
    /// Efekt uboczny jest pożądany: dwie komendy różniące się wyłącznie tokenem dają
    /// ten sam odcisk, więc "ignoruj" przeżywa rotację klucza.
    private static func fingerprint(_ command: String) -> String {
        SecretMasker.mask(command.split(separator: " ").prefix(4).joined(separator: " "))
    }
}
