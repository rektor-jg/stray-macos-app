import Foundation

enum DiskCategory: String, Codable, Sendable, CaseIterable {
    case agentData      // the agents' own directories
    case deadArtifact   // leftover artifact of a project that no longer exists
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

    /// How much of this item can realistically be deleted — computed ONCE, at scan time.
    ///
    /// For everything except scratchpads this is simply `bytes`. For them we have to
    /// walk into the directory and measure the subdirectories that will actually go away —
    /// which means `du` on each of them.
    ///
    /// The field exists SO THAT THE UI NEVER COMPUTES THIS. Previously `DiskView`
    /// called `DiskActions.deletableBytes` from the view body to build the button label —
    /// and SwiftUI re-evaluates the body on every engine tick, i.e. every 3 s.
    /// The app forked `du` and walked the disk in a loop, on the main thread:
    /// a measured 9.6% of a core, constantly, against the 0.03% promised in the README.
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

    /// Items grouped by confidence level, most certain first.
    ///
    /// The order is not cosmetic. A flat list sorted by size put the largest npm cache
    /// at the top — i.e. one INFERRED from circumstantial evidence — and pushed the measured
    /// agent directories further down. The user reads from the top and deletes from the top, so
    /// the list order is in practice a recommendation. What we recommend should be the sure things.
    ///
    /// Same grouping and same order as in `--disk`; previously the GUI and CLI
    /// showed the same data in two different orders.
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
