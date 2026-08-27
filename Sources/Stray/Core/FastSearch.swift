import Foundation

extension StringProtocol {

    /// Szukanie podnapisu bez mostka do NSString, bez lokalizacji i bez alokacji.
    ///
    /// `String.contains(_:)` przy zaimportowanym Foundation NIE jest metodą biblioteki
    /// standardowej — przesłania ją `StringProtocol.contains`, która schodzi do
    /// `range(of:options:range:locale:)`, czyli do porównania świadomego lokalizacji
    /// i równoważności kanonicznej. Za wyszukanie stałej ASCII płaci się wtedy
    /// mostkiem i normalizacją Unicode.
    ///
    /// ZMIERZONE na prawdziwych liniach poleceń, szukanie „/System/Library/":
    ///
    ///     contains          [Foundation]   2162 ns
    ///     range(of:.literal)                801 ns
    ///     containsLiteral                   216 ns   ← 10×
    ///
    /// Ma to znaczenie, bo `AgentSignatures.isAgent(name:command:)` woła to dla KAŻDEGO
    /// z ~500 procesów w KAŻDYM takcie — razem z `ProcessRules` i `Titles.short`
    /// to kilka tysięcy wywołań na takt.
    ///
    /// Dopasowanie jest bajt w bajt po UTF-8. Dla igieł, których tu szukamy — ścieżek
    /// i nazw narzędzi, samo ASCII — to jest DOKŁADNIE ta semantyka, której chcemy:
    /// „é" zapisane jako jeden bajt i jako „e" + akcent mają NIE być tym samym,
    /// bo to dwie różne ścieżki na dysku.
    func containsLiteral<S: StringProtocol>(_ needle: S) -> Bool {
        let n = needle.utf8, h = self.utf8
        guard let first = n.first, n.count <= h.count else { return n.isEmpty }
        var i = h.startIndex
        var remaining = h.count - n.count
        while true {
            if h[i] == first {
                var hi = h.index(after: i), ni = n.index(after: n.startIndex)
                while ni != n.endIndex, h[hi] == n[ni] {
                    hi = h.index(after: hi); ni = n.index(after: ni)
                }
                if ni == n.endIndex { return true }
            }
            // Zejście z ostatniej możliwej pozycji startu, nie z końca stogu:
            // dalej igła i tak by się nie zmieściła.
            if remaining == 0 { return false }
            remaining -= 1
            i = h.index(after: i)
        }
    }
}
