import Foundation

enum DiskCategory: String, Codable, Sendable, CaseIterable {
    case agentData      // własne katalogi agentów
    case deadArtifact   // artefakt po projekcie, którego już nie ma
    case buildCache     // DerivedData, gradle, CoreSimulator
    case packageCache   // npm, pnpm, yarn
    case nodeModules

    var label: String {
        switch self {
        case .agentData:    return L("disk.category.agentData")
        case .deadArtifact: return L("disk.category.deadArtifact")
        case .buildCache:   return L("disk.category.buildCache")
        case .packageCache: return L("disk.category.packageCache")
        case .nodeModules:  return L("disk.category.nodeModules")
        }
    }
}

struct DiskItem: Codable, Sendable, Identifiable {
    let path: String
    let displayName: String
    let bytes: UInt64
    let category: DiskCategory
    let confidenceRaw: Int
    let safeToDelete: Bool
    let note: String
    let suggestedCommand: String?

    /// Ile z tej pozycji da się realnie usunąć — policzone RAZ, przy skanie.
    ///
    /// Dla wszystkiego poza scratchpadami to po prostu `bytes`. Dla nich trzeba
    /// wejść do katalogu i zmierzyć te podkatalogi, które faktycznie znikną —
    /// a to znaczy `du` na każdym z nich.
    ///
    /// Pole istnieje, ŻEBY INTERFEJS NIGDY TEGO NIE LICZYŁ. Wcześniej `DiskView`
    /// wołał `DiskActions.deletableBytes` z ciała widoku, żeby złożyć napis na
    /// przycisku — a SwiftUI odświeża ciało przy każdym takcie silnika, czyli co 3 s.
    /// Aplikacja forkowała `du` i chodziła po dysku w kółko, na głównym wątku:
    /// zmierzone 9,6% rdzenia bez przerwy, przy obiecanych w README 0,03%.
    var deletableBytes: UInt64 = 0

    var id: String { path }
    var confidence: Confidence { Confidence(rawValue: confidenceRaw) ?? .inferred }
}

struct DiskReport: Codable, Sendable {
    var items: [DiskItem] = []
    var scannedAt: Date = Date()
    var durationSeconds: Double = 0

    func total(_ confidence: Confidence) -> UInt64 {
        items.filter { $0.confidence == confidence }.reduce(0) { $0 + $1.bytes }
    }
    var reclaimable: UInt64 { items.filter(\.safeToDelete).reduce(0) { $0 + $1.bytes } }
    var grandTotal: UInt64 { items.reduce(0) { $0 + $1.bytes } }

    /// Pozycje pogrupowane po poziomie pewności, od najpewniejszych.
    ///
    /// Kolejność nie jest kosmetyką. Płaska lista sortowana po rozmiarze stawiała na górze
    /// największy cache npm — czyli WYWNIOSKOWANY z poszlak — a zmierzone katalogi agenta
    /// spychała niżej. Użytkownik czyta od góry i kasuje od góry, więc porządek listy
    /// jest w praktyce rekomendacją. Rekomendować należy pewniaki.
    ///
    /// Ten sam podział i ta sama kolejność co w `--disk`; wcześniej GUI i CLI
    /// pokazywały te same dane w dwóch różnych porządkach.
    func groupedByConfidence(_ items: [DiskItem]? = nil) -> [(Confidence, [DiskItem])] {
        let source = items ?? self.items
        return [Confidence.measured, .traced, .inferred].compactMap { conf in
            let group = source.filter { $0.confidence == conf }
            return group.isEmpty ? nil : (conf, group)
        }
    }

    func byCategory() -> [(DiskCategory, UInt64)] {
        DiskCategory.allCases
            .map { cat in (cat, items.filter { $0.category == cat }.reduce(0) { $0 + $1.bytes }) }
            .filter { $0.1 > 0 }
            .sorted { $0.1 > $1.1 }
    }
}
