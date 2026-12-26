import Foundation
import UniformTypeIdentifiers

public enum PerceptualAlgorithm: String, CaseIterable, Sendable, Codable {
    case pHash = "pHash (DCT)"
    case dHash = "dHash (Gradient)"
    case wHash = "wHash (Haar Wavelet)"
    case visionFeaturePrint = "Apple Vision"
}

public enum TimestampPreference: String, CaseIterable, Sendable, Codable {
    case oldest = "Oldest capture"
    case newest = "Newest capture"
}

public enum MediaFormatFidelity: Int, Comparable, Sendable, Codable {
    case unknown = 0
    case lossyCompressed = 1 // JPEG, WebP, MP4, MOV, M4V
    case heic = 2            // HEIC, HEIF, AVIF
    case lossless = 3        // PNG, TIFF, BMP
    case raw = 4             // DNG, ProRAW, CR2, CR3, NEF, ARW, RAF, ORF

    public static func < (lhs: MediaFormatFidelity, rhs: MediaFormatFidelity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var label: String {
        switch self {
        case .raw: return "RAW"
        case .lossless: return "Lossless"
        case .heic: return "HEIC"
        case .lossyCompressed: return "Lossy"
        case .unknown: return "Media"
        }
    }

    public static func infer(filename: String, utiIdentifier: String? = nil) -> MediaFormatFidelity {
        if let uti = utiIdentifier?.lowercased() {
            if uti.contains("raw") || uti.contains("dng") { return .raw }
            if uti.contains("png") || uti.contains("tiff") || uti.contains("bmp") { return .lossless }
            if uti.contains("heic") || uti.contains("heif") || uti.contains("avif") { return .heic }
            if uti.contains("jpeg") || uti.contains("jpg") || uti.contains("webp") || uti.contains("mpeg") || uti.contains("quicktime") {
                return .lossyCompressed
            }
        }
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2", "pef", "srw":
            return .raw
        case "png", "tif", "tiff", "bmp":
            return .lossless
        case "heic", "heif", "avif":
            return .heic
        case "jpg", "jpeg", "jpe", "webp", "mov", "mp4", "m4v":
            return .lossyCompressed
        default:
            return .unknown
        }
    }
}

public enum AssetMediaKind: String, Sendable, Codable, Comparable {
    case photo
    case video
    case livePhoto

    private var rank: Int {
        switch self {
        case .photo: return 0
        case .video: return 1
        case .livePhoto: return 2
        }
    }

    public static func < (lhs: AssetMediaKind, rhs: AssetMediaKind) -> Bool {
        lhs.rank < rhs.rank
    }
}

public enum MatchTier: String, Sendable, Codable {
    case exactSHA256 = "Exact SHA-256"
    case perceptualImage = "Perceptual"
    case videoKeyframes = "Video Keyframes"
}

public struct ImageSignature: Hashable, Sendable, Codable {
    /// Four dihedral rotations (0, 90, 180, 270 degrees) packed inline in SIMD4 registers (zero heap allocations).
    public let pTuple: SIMD4<UInt64>
    public let dTuple: SIMD4<UInt64>
    public let wTuple: SIMD4<UInt64>
    public let pCount: UInt8
    public let dCount: UInt8
    public let wCount: UInt8
    /// Up to four dihedral rotations (0, 90, 180, 270 degrees) of L2-normalized Vision feature print vectors.
    public let visionPrints: [Data]
    /// Canonical 0-degree video keyframe pHashes.
    public let videoFrameHashes: [UInt64]
    /// Four dihedral pHashes per sampled video keyframe.
    public let videoRotationalFrameHashes: [[UInt64]]
    public let isCorrupt: Bool
    public let isSkippedICloud: Bool

    public var pHashes: [UInt64] { Self.unpack(pTuple, count: pCount) }
    public var dHashes: [UInt64] { Self.unpack(dTuple, count: dCount) }
    public var wHashes: [UInt64] { Self.unpack(wTuple, count: wCount) }

    public var visionPrint: Data? {
        visionPrints.first
    }

    @inline(__always)
    public func hashTuple(for algorithm: PerceptualAlgorithm) -> (hashes: SIMD4<UInt64>, count: Int) {
        switch algorithm {
        case .pHash, .visionFeaturePrint:
            return (pTuple, Int(pCount))
        case .dHash:
            return (dTuple, Int(dCount))
        case .wHash:
            return (wTuple, Int(wCount))
        }
    }

    @inline(__always)
    private static func pack(_ values: [UInt64]) -> (SIMD4<UInt64>, UInt8) {
        let count = min(4, values.count)
        let v0 = count > 0 ? values[0] : 0
        let v1 = count > 1 ? values[1] : 0
        let v2 = count > 2 ? values[2] : 0
        let v3 = count > 3 ? values[3] : 0
        return (SIMD4<UInt64>(v0, v1, v2, v3), UInt8(count))
    }

    @inline(__always)
    private static func unpack(_ tuple: SIMD4<UInt64>, count: UInt8) -> [UInt64] {
        switch count {
        case 0: return []
        case 1: return [tuple[0]]
        case 2: return [tuple[0], tuple[1]]
        case 3: return [tuple[0], tuple[1], tuple[2]]
        default: return [tuple[0], tuple[1], tuple[2], tuple[3]]
        }
    }

    public init(
        pTuple: SIMD4<UInt64>,
        pCount: UInt8,
        dTuple: SIMD4<UInt64>,
        dCount: UInt8,
        wTuple: SIMD4<UInt64>,
        wCount: UInt8,
        visionPrints: [Data] = [],
        videoFrameHashes: [UInt64] = [],
        videoRotationalFrameHashes: [[UInt64]] = [],
        isCorrupt: Bool,
        isSkippedICloud: Bool = false
    ) {
        self.pTuple = pTuple
        self.pCount = min(4, pCount)
        self.dTuple = dTuple
        self.dCount = min(4, dCount)
        self.wTuple = wTuple
        self.wCount = min(4, wCount)
        self.visionPrints = visionPrints
        self.videoFrameHashes = videoFrameHashes
        if !videoRotationalFrameHashes.isEmpty {
            self.videoRotationalFrameHashes = videoRotationalFrameHashes
        } else if !videoFrameHashes.isEmpty {
            self.videoRotationalFrameHashes = videoFrameHashes.map { [$0] }
        } else {
            self.videoRotationalFrameHashes = []
        }
        self.isCorrupt = isCorrupt
        self.isSkippedICloud = isSkippedICloud
    }

    public init(
        pHashes: [UInt64],
        dHashes: [UInt64],
        wHashes: [UInt64],
        visionPrint: Data? = nil,
        visionPrints: [Data]? = nil,
        videoFrameHashes: [UInt64] = [],
        videoRotationalFrameHashes: [[UInt64]] = [],
        isCorrupt: Bool,
        isSkippedICloud: Bool = false
    ) {
        let p = Self.pack(pHashes)
        let d = Self.pack(dHashes)
        let w = Self.pack(wHashes)
        let prints: [Data]
        if let visionPrints {
            prints = visionPrints
        } else if let visionPrint {
            prints = [visionPrint]
        } else {
            prints = []
        }
        self.init(
            pTuple: p.0,
            pCount: p.1,
            dTuple: d.0,
            dCount: d.1,
            wTuple: w.0,
            wCount: w.1,
            visionPrints: prints,
            videoFrameHashes: videoFrameHashes,
            videoRotationalFrameHashes: videoRotationalFrameHashes,
            isCorrupt: isCorrupt,
            isSkippedICloud: isSkippedICloud
        )
    }

    private enum CodingKeys: String, CodingKey {
        case pHashes
        case dHashes
        case wHashes
        case visionPrint
        case visionPrints
        case videoFrameHashes
        case videoRotationalFrameHashes
        case isCorrupt
        case isSkippedICloud
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let p = try c.decodeIfPresent([UInt64].self, forKey: .pHashes) ?? []
        let d = try c.decodeIfPresent([UInt64].self, forKey: .dHashes) ?? []
        let w = try c.decodeIfPresent([UInt64].self, forKey: .wHashes) ?? []
        let vList = try c.decodeIfPresent([Data].self, forKey: .visionPrints)
        let vSingle = try c.decodeIfPresent(Data.self, forKey: .visionPrint)
        let vf = try c.decodeIfPresent([UInt64].self, forKey: .videoFrameHashes) ?? []
        let vrf = try c.decodeIfPresent([[UInt64]].self, forKey: .videoRotationalFrameHashes) ?? []
        let corrupt = try c.decodeIfPresent(Bool.self, forKey: .isCorrupt) ?? false
        let skipped = try c.decodeIfPresent(Bool.self, forKey: .isSkippedICloud) ?? false
        self.init(
            pHashes: p,
            dHashes: d,
            wHashes: w,
            visionPrint: vSingle,
            visionPrints: vList,
            videoFrameHashes: vf,
            videoRotationalFrameHashes: vrf,
            isCorrupt: corrupt,
            isSkippedICloud: skipped
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(pHashes, forKey: .pHashes)
        try c.encode(dHashes, forKey: .dHashes)
        try c.encode(wHashes, forKey: .wHashes)
        try c.encode(visionPrints, forKey: .visionPrints)
        try c.encode(videoFrameHashes, forKey: .videoFrameHashes)
        try c.encode(videoRotationalFrameHashes, forKey: .videoRotationalFrameHashes)
        try c.encode(isCorrupt, forKey: .isCorrupt)
        try c.encode(isSkippedICloud, forKey: .isSkippedICloud)
    }

    public static let corrupt = ImageSignature(
        pHashes: [],
        dHashes: [],
        wHashes: [],
        visionPrints: [],
        videoFrameHashes: [],
        videoRotationalFrameHashes: [],
        isCorrupt: true,
        isSkippedICloud: false
    )

    public static let skippedICloud = ImageSignature(
        pHashes: [],
        dHashes: [],
        wHashes: [],
        visionPrints: [],
        videoFrameHashes: [],
        videoRotationalFrameHashes: [],
        isCorrupt: false,
        isSkippedICloud: true
    )
}

public struct CandidateAsset: Identifiable, Hashable, Sendable, Codable {
    public let id: String // PHAsset.localIdentifier or file URL string
    public let filename: String
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let byteSize: Int64
    public let duration: TimeInterval
    public let creationDate: Date?
    public let modificationDate: Date?
    public let formatFidelity: MediaFormatFidelity
    public let mediaKind: AssetMediaKind
    public let isFavorite: Bool
    public let inProtectedAlbum: Bool
    public let hasLocation: Bool
    public let isCorrupt: Bool
    public let localFileURL: URL?

    public init(
        id: String,
        filename: String,
        pixelWidth: Int,
        pixelHeight: Int,
        byteSize: Int64,
        duration: TimeInterval = 0,
        creationDate: Date?,
        modificationDate: Date? = nil,
        formatFidelity: MediaFormatFidelity? = nil,
        mediaKind: AssetMediaKind = .photo,
        isFavorite: Bool = false,
        inProtectedAlbum: Bool = false,
        hasLocation: Bool = false,
        isCorrupt: Bool = false,
        localFileURL: URL? = nil
    ) {
        self.id = id
        self.filename = filename
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.byteSize = byteSize
        self.duration = duration
        self.creationDate = creationDate
        self.modificationDate = modificationDate
        self.formatFidelity = formatFidelity ?? MediaFormatFidelity.infer(filename: filename)
        self.mediaKind = mediaKind
        self.isFavorite = isFavorite
        self.inProtectedAlbum = inProtectedAlbum
        self.hasLocation = hasLocation
        self.isCorrupt = isCorrupt
        self.localFileURL = localFileURL
    }

    public var pixelCount: Int64 {
        Int64(pixelWidth) * Int64(pixelHeight)
    }

    /// Coarse resolution tier ensuring a tiny thumbnail (e.g. 320x240 PNG) can never outrank
    /// a full-resolution camera original (e.g. 48 MP HEIC/JPEG), while preserving format fidelity
    /// (RAW > PNG > HEIC > JPEG) across comparable resolutions under a strict total order.
    public var resolutionTier: Int {
        let px = pixelCount
        if px >= 6_000_000 { return 3 } // 6 MP+ (full camera / 4K+ originals)
        if px >= 1_500_000 { return 2 } // 1.5–6 MP (HD / medium export)
        if px >= 350_000 { return 1 }   // 0.35–1.5 MP (small web / messaging share)
        return 0                        // < 0.35 MP (thumbnails / icons)
    }

    public var formatLabel: String {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2", "pef", "srw":
            return "RAW"
        case "png":
            return "PNG"
        case "tif", "tiff":
            return "TIFF"
        case "bmp":
            return "BMP"
        case "heic", "heif":
            return "HEIC"
        case "avif":
            return "AVIF"
        case "webp":
            return "WebP"
        case "jpg", "jpeg", "jpe":
            return "JPEG"
        case "mov":
            return "MOV"
        case "mp4":
            return "MP4"
        case "m4v":
            return "M4V"
        default:
            if formatFidelity == .raw { return "RAW" }
            if formatFidelity == .heic { return "HEIC" }
            if formatFidelity == .lossless { return "PNG" }
            if mediaKind == .video { return "Video" }
            return formatFidelity == .lossyCompressed ? "JPEG" : formatFidelity.label
        }
    }

    public var megapixelsText: String {
        let mp = Double(pixelCount) / 1_000_000.0
        if mp >= 10 {
            return String(format: "%.0f MP", mp)
        } else if mp >= 0.1 {
            return String(format: "%.1f MP", mp)
        }
        return "\(pixelWidth)×\(pixelHeight)"
    }
}

public struct DuplicateGroup: Identifiable, Hashable, Sendable {
    public let id: String
    public let matchTier: MatchTier
    public let similarityPercent: Int
    public let assets: [CandidateAsset]
    public var keeperID: String
    public let stageIDs: [String]

    public init(
        id: String? = nil,
        matchTier: MatchTier,
        similarityPercent: Int,
        assets: [CandidateAsset],
        keeperID: String,
        stageIDs: [String]
    ) {
        self.id = id ?? assets.map(\.id).sorted().joined(separator: "|")
        self.matchTier = matchTier
        self.similarityPercent = similarityPercent
        self.assets = assets
        self.keeperID = keeperID
        self.stageIDs = stageIDs
    }

    public func stageableAssets(
        overrideKeeperID: String? = nil,
        excludedAssetIDs: Set<String> = [],
        stagedAssetIDs: Set<String> = [],
        protectFavorites: Bool = true
    ) -> [CandidateAsset] {
        let activeKeeper = overrideKeeperID ?? keeperID
        return assets.filter { asset in
            guard asset.id != activeKeeper else { return false }
            if !excludedAssetIDs.isEmpty && excludedAssetIDs.contains(asset.id) { return false }
            if !stagedAssetIDs.isEmpty && stagedAssetIDs.contains(asset.id) { return false }
            if asset.inProtectedAlbum { return false }
            if protectFavorites && asset.isFavorite { return false }
            return true
        }
    }

    public func reclaimableBytes(
        overrideKeeperID: String? = nil,
        excludedAssetIDs: Set<String> = [],
        stagedAssetIDs: Set<String> = [],
        protectFavorites: Bool = true
    ) -> Int64 {
        let activeKeeper = overrideKeeperID ?? keeperID
        var sum: Int64 = 0
        for asset in assets {
            guard asset.id != activeKeeper else { continue }
            if !excludedAssetIDs.isEmpty && excludedAssetIDs.contains(asset.id) { continue }
            if !stagedAssetIDs.isEmpty && stagedAssetIDs.contains(asset.id) { continue }
            if asset.inProtectedAlbum { continue }
            if protectFavorites && asset.isFavorite { continue }
            sum += max(0, asset.byteSize)
        }
        return sum
    }
}

public struct ScanProgress: Sendable, Equatable {
    public let phase: String
    public let completed: Int
    public let total: Int

    public init(phase: String, completed: Int, total: Int) {
        self.phase = phase
        self.completed = completed
        self.total = total
    }

    public var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1.0, max(0.0, Double(completed) / Double(total)))
    }
}

public struct ScannedItemRecord: Sendable {
    public let asset: CandidateAsset
    public let exactSHA256: String?
    public let signature: ImageSignature

    public init(asset: CandidateAsset, exactSHA256: String?, signature: ImageSignature) {
        self.asset = asset
        self.exactSHA256 = exactSHA256
        self.signature = signature
    }
}

public struct ScanSession: Sendable {
    public let records: [ScannedItemRecord]
    public let groups: [DuplicateGroup]
    public let scannedCount: Int
    public let cacheHitCount: Int
    public let skippedICloudCount: Int
    public let elapsedSeconds: Double

    public init(
        records: [ScannedItemRecord],
        groups: [DuplicateGroup],
        scannedCount: Int,
        cacheHitCount: Int,
        skippedICloudCount: Int = 0,
        elapsedSeconds: Double = 0
    ) {
        self.records = records
        self.groups = groups
        self.scannedCount = scannedCount
        self.cacheHitCount = cacheHitCount
        self.skippedICloudCount = skippedICloudCount
        self.elapsedSeconds = elapsedSeconds
    }
}

public struct KeepPolicy: Sendable, Codable, Equatable {
    public var protectFavorites: Bool
    public var timePreference: TimestampPreference

    public init(protectFavorites: Bool = true, timePreference: TimestampPreference = .oldest) {
        self.protectFavorites = protectFavorites
        self.timePreference = timePreference
    }

    /// Elects the single keeper ID and returns candidate IDs eligible for staging into "Review Duplicates".
    /// Hard safety invariant: at least one non-corrupt asset remains unselected in every non-empty group.
    public func selectDuplicatesToStage(in group: [CandidateAsset]) -> (keeperID: String?, stageIDs: [String]) {
        guard group.count >= 2 else { return (group.first?.id, []) }

        let ranked = group.sorted { lhs, rhs in
            // 1. Corrupt decode guard: intact always beats corrupt.
            if lhs.isCorrupt != rhs.isCorrupt { return !lhs.isCorrupt }

            // 2. Protected locks: Protected album or (when enabled) Favorite.
            let lhsLocked = lhs.inProtectedAlbum || (protectFavorites && lhs.isFavorite)
            let rhsLocked = rhs.inProtectedAlbum || (protectFavorites && rhs.isFavorite)
            if lhsLocked != rhsLocked { return lhsLocked }

            // 3. Resolution tier guard (prevents tiny PNG thumbnails from displacing full-res camera originals).
            if lhs.resolutionTier != rhs.resolutionTier { return lhs.resolutionTier > rhs.resolutionTier }

            // 4. Format fidelity (RAW > Lossless > HEIC > Lossy) and Live Photo pairing within the same tier.
            if lhs.formatFidelity != rhs.formatFidelity { return lhs.formatFidelity > rhs.formatFidelity }
            if lhs.mediaKind != rhs.mediaKind { return lhs.mediaKind > rhs.mediaKind }

            // 5. Fine resolution (pixel dimensions) and bitrate / file byte size.
            if lhs.pixelCount != rhs.pixelCount { return lhs.pixelCount > rhs.pixelCount }
            if lhs.byteSize != rhs.byteSize { return lhs.byteSize > rhs.byteSize }

            // 6. Metadata completeness (GPS, EXIF creationDate presence) and capture timestamp (strict total order).
            if lhs.hasLocation != rhs.hasLocation { return lhs.hasLocation }
            let lhsHasDate = (lhs.creationDate != nil)
            let rhsHasDate = (rhs.creationDate != nil)
            if lhsHasDate != rhsHasDate { return lhsHasDate }
            if let lDate = lhs.creationDate, let rDate = rhs.creationDate, lDate != rDate {
                return timePreference == .oldest ? (lDate < rDate) : (lDate > rDate)
            }
            return lhs.id < rhs.id
        }

        guard let keeper = ranked.first, !keeper.isCorrupt else {
            return (nil, [])
        }

        let stageIDs = ranked.dropFirst().compactMap { asset -> String? in
            if asset.inProtectedAlbum { return nil }
            if protectFavorites && asset.isFavorite { return nil }
            return asset.id
        }
        return (keeper.id, stageIDs)
    }

    /// Explains the exact top-priority rule that elected `keeper` ahead of `candidate`.
    public func decisionReason(keeper: CandidateAsset, over candidate: CandidateAsset) -> String {
        if !keeper.isCorrupt && candidate.isCorrupt {
            return "Intact decode over corrupt media"
        }
        let keeperLocked = keeper.inProtectedAlbum || (protectFavorites && keeper.isFavorite)
        let candLocked = candidate.inProtectedAlbum || (protectFavorites && candidate.isFavorite)
        if keeperLocked && !candLocked {
            if keeper.inProtectedAlbum { return "Locked in Protected Album" }
            return "Locked Favorite"
        }
        if keeper.resolutionTier != candidate.resolutionTier {
            return keeper.resolutionTier > candidate.resolutionTier
                ? "Substantially higher resolution (\(keeper.megapixelsText) over \(candidate.megapixelsText))"
                : "Manual keeper override (\(keeper.megapixelsText) vs \(candidate.megapixelsText))"
        }
        if keeper.formatFidelity != candidate.formatFidelity {
            return keeper.formatFidelity > candidate.formatFidelity
                ? "Higher format fidelity (\(keeper.formatLabel) over \(candidate.formatLabel))"
                : "Manual keeper override (\(keeper.formatLabel) vs \(candidate.formatLabel))"
        }
        if keeper.mediaKind != candidate.mediaKind {
            return keeper.mediaKind > candidate.mediaKind
                ? "Preserves \(keeper.mediaKind.rawValue) over \(candidate.mediaKind.rawValue)"
                : "Manual keeper override"
        }
        if keeper.pixelCount != candidate.pixelCount {
            return keeper.pixelCount > candidate.pixelCount
                ? "Higher resolution (\(keeper.megapixelsText) over \(candidate.megapixelsText))"
                : "Manual keeper override"
        }
        if keeper.byteSize != candidate.byteSize && keeper.byteSize > 0 && candidate.byteSize > 0 {
            let kSize = ByteCountFormatter.string(fromByteCount: keeper.byteSize, countStyle: .file)
            let cSize = ByteCountFormatter.string(fromByteCount: candidate.byteSize, countStyle: .file)
            return keeper.byteSize > candidate.byteSize
                ? "Higher bitrate / size (\(kSize) over \(cSize))"
                : "Manual keeper override"
        }
        if keeper.hasLocation != candidate.hasLocation && keeper.hasLocation {
            return "Retains GPS location metadata"
        }
        if keeper.creationDate != nil && candidate.creationDate == nil {
            return "Retains EXIF capture date"
        }
        if let lDate = keeper.creationDate, let rDate = candidate.creationDate, lDate != rDate {
            if timePreference == .oldest && lDate < rDate {
                return "Earliest capture timestamp"
            }
            if timePreference == .newest && lDate > rDate {
                return "Newest capture timestamp"
            }
        }
        return "Deterministic tie-break (identical metadata)"
    }
}
