import Foundation

public enum PerceptualAlgorithm: String, CaseIterable, Sendable, Codable {
    case pHash = "pHash (DCT)"
    case dHash = "dHash (Gradient)"
    case wHash = "wHash (Haar Wavelet)"
    case visionFeaturePrint = "Apple Vision"
}

public enum TimestampPreference: String, CaseIterable, Sendable, Codable {
    case oldest
    case newest
}

public struct CandidateAsset: Identifiable, Hashable, Sendable {
    public let id: String // PHAsset.localIdentifier
    public let filename: String
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let byteSize: Int64
    public let creationDate: Date?
    public let isFavorite: Bool
    public let hasLocation: Bool
    public let isCorrupt: Bool

    public init(
        id: String,
        filename: String,
        pixelWidth: Int,
        pixelHeight: Int,
        byteSize: Int64,
        creationDate: Date?,
        isFavorite: Bool = false,
        hasLocation: Bool = false,
        isCorrupt: Bool = false
    ) {
        self.id = id
        self.filename = filename
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.byteSize = byteSize
        self.creationDate = creationDate
        self.isFavorite = isFavorite
        self.hasLocation = hasLocation
        self.isCorrupt = isCorrupt
    }

    public var pixelCount: Int64 {
        Int64(pixelWidth) * Int64(pixelHeight)
    }
}

public struct KeepPolicy: Sendable, Codable {
    public var protectFavorites: Bool
    public var timePreference: TimestampPreference

    public init(protectFavorites: Bool = true, timePreference: TimestampPreference = .oldest) {
        self.protectFavorites = protectFavorites
        self.timePreference = timePreference
    }

    /// Elects the single keeper ID and returns candidate IDs eligible for staging into "Review Duplicates".
    /// Guarantees at least one non-corrupt asset remains unselected in every non-empty group.
    public func selectDuplicatesToStage(in group: [CandidateAsset]) -> (keeperID: String?, stageIDs: [String]) {
        guard group.count >= 2 else { return (group.first?.id, []) }

        let ranked = group.sorted { lhs, rhs in
            if lhs.isCorrupt != rhs.isCorrupt { return !lhs.isCorrupt }
            if protectFavorites && lhs.isFavorite != rhs.isFavorite { return lhs.isFavorite }
            if lhs.pixelCount != rhs.pixelCount { return lhs.pixelCount > rhs.pixelCount }
            if lhs.byteSize != rhs.byteSize { return lhs.byteSize > rhs.byteSize }
            if lhs.hasLocation != rhs.hasLocation { return lhs.hasLocation }
            if let lDate = lhs.creationDate, let rDate = rhs.creationDate, lDate != rDate {
                return timePreference == .oldest ? (lDate < rDate) : (lDate > rDate)
            }
            return lhs.id < rhs.id
        }

        guard let keeper = ranked.first, !keeper.isCorrupt else {
            return (nil, [])
        }

        let stageIDs = ranked.dropFirst().compactMap { asset -> String? in
            if protectFavorites && asset.isFavorite {
                return nil
            }
            return asset.id
        }
        return (keeper.id, stageIDs)
    }
}
