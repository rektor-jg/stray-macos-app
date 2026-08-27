import Foundation

/// JEDYNE miejsce w tym programie, które wychodzi do sieci.
///
/// Do tej pory binarka nie umiała tego fizycznie i był to świadomy element produktu,
/// pilnowany testem przelatującym `nm` po symbolach. Ta gwarancja znaczyła tu więcej
/// niż w zwykłej aplikacji: Stray czyta ZMIENNE ŚRODOWISKOWE CUDZYCH PROCESÓW,
/// czyli przechodzi obok tokenów, kluczy API i haseł. „Ta binarka nie umie wyjść
/// do sieci" było częścią jej wiarygodności, a nie ozdobnikiem.
///
/// Skoro gwarancja została zmieniona, musi zostać zastąpiona czymś sprawdzalnym,
/// a nie samą deklaracją. Stąd kształt tego typu:
///
///   · **Domyślnie wyłączone.** Bez świadomego włączenia nie powstaje ani jedno połączenie.
///   · **Jeden przypięty adres**, zbudowany w osobnej funkcji, żeby test mógł obejrzeć
///     dokładnie to, co wychodzi — metodę, nagłówki i brak treści.
///   · **Zapytanie GET bez treści.** Nie ma czym wysłać niczego o maszynie.
///   · **Sesja efemeryczna** — bez ciasteczek, bez cache'u, bez magazynu poświadczeń.
///   · **`User-Agent` bez wersji i bez systemu.** Domyślny nagłówek URLSession zdradza
///     nazwę aplikacji, jej wersję i wersję macOS; nadpisujemy go stałą.
///   · **Nic nie pobiera i nic nie instaluje.** Najwyżej otwiera przeglądarkę.
///
/// Świadomie NIE ma tu automatycznej instalacji. Program, który sam podmienia własną
/// binarkę, musi mieć kanał aktualizacji godny zaufania na poziomie tego, co ten program
/// czyta — a to jest osobna, znacznie większa decyzja niż plakietka w stopce.
@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    struct Available: Sendable, Equatable {
        let version: String
        let url: URL
    }

    /// Adres jest przypięty na stałe. Nie pochodzi z konfiguracji ani z odpowiedzi serwera,
    /// więc nie da się go przekierować niczym poza zmianą kodu.
    static let endpoint = URL(string:
        "https://api.github.com/repos/rektor-jg/stray-macos-app/releases/latest")!

    /// Nie `private` — test pilnuje, że pod TYM kluczem brak wpisu znaczy „wyłączone".
    static let enabledKey = "stray.updates.enabled"
    private static let lastCheckKey = "stray.updates.lastCheck"
    /// Raz na dobę. Sprawdzanie przy każdym starcie zamieniłoby plakietkę w licznik uruchomień.
    private static let interval: TimeInterval = 24 * 60 * 60

    @Published private(set) var available: Available?
    @Published private(set) var lastError: String?

    /// Domyślnie `false`. `UserDefaults.bool(forKey:)` zwraca `false` dla brakującego
    /// klucza, więc świeża instalacja nigdy nie odezwie się do sieci sama z siebie.
    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            if isEnabled {
                Task { await check(force: true) }
            } else {
                available = nil
                lastError = nil
            }
        }
    }

    private init() {
        isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
    }

    nonisolated static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    /// Zapytanie zbudowane osobno od wysłania — żeby dało się je obejrzeć w teście
    /// bez dotykania sieci. `nonisolated`, bo nie dotyka stanu: gdyby wymagało
    /// głównego aktora, audyt tego, co wychodzi, byłby trudniejszy niż sam kod.
    nonisolated static func request() -> URLRequest {
        var r = URLRequest(url: endpoint)
        r.httpMethod = "GET"
        r.httpBody = nil
        r.timeoutInterval = 10
        r.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        // Stała, bez wersji i bez systemu — nagłówek domyślny zdradzałby oba.
        r.setValue("Stray", forHTTPHeaderField: "User-Agent")
        return r
    }

    func startIfEnabled() {
        guard isEnabled else { return }
        Task { await check() }
    }

    func check(force: Bool = false) async {
        guard isEnabled else { return }
        if !force, let last = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date,
           Date().timeIntervalSince(last) < Self.interval {
            return
        }

        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        // Znacznik stawiamy PRZED zapytaniem, nie po udanej odpowiedzi.
        //
        // Inaczej limituje się tylko sukces: repo bez wydań zwraca 404, brak sieci
        // rzuca wyjątkiem — i w obu przypadkach próba szłaby przy KAŻDYM starcie.
        // Doba przerwy ma dotyczyć prób, nie wyników.
        UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)

        do {
            let (data, response) = try await session.data(for: Self.request())
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                lastError = L("update.error"); return
            }
            let release = try JSONDecoder().decode(Release.self, from: data)
            guard let url = URL(string: release.html_url) else { lastError = nil; return }
            let latest = release.tag_name
            available = Self.isNewer(latest, than: Self.currentVersion)
                ? Available(version: Self.normalize(latest), url: url)
                : nil
            lastError = nil
        } catch {
            // Brak sieci nie jest awarią aplikacji — to narzędzie ma działać offline.
            lastError = L("update.error")
        }
    }

    /// Tylko te dwa pola. Reszta odpowiedzi GitHuba nas nie interesuje i nie jest parsowana.
    private struct Release: Decodable {
        let tag_name: String
        let html_url: String
    }

    nonisolated static func normalize(_ tag: String) -> String {
        tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
    }

    /// Porównanie po członach liczbowych, nie leksykograficzne — inaczej „0.10.0"
    /// wypadłoby starsze niż „0.9.0".
    nonisolated static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = parts(candidate), b = parts(current)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    nonisolated private static func parts(_ version: String) -> [Int] {
        normalize(version)
            .split(separator: "-").first.map(String.init)?          // odetnij "-beta1"
            .split(separator: ".").map { Int($0) ?? 0 } ?? []
    }
}
