import Foundation

public enum DuplicateReportFormat: String, CaseIterable, Identifiable, Sendable {
    case json = "JSON (.json)"
    case csv = "CSV (.csv)"

    public var id: String { rawValue }

    public var fileExtension: String {
        switch self {
        case .json: return "json"
        case .csv: return "csv"
        }
    }
}

public enum DuplicateCandidateDisposition: String, Codable, Equatable, Sendable {
    case keeper
    case stage
    case skipped
    case protected
    case staged
}

public struct DuplicateReportSummary: Codable, Equatable, Sendable {
    public let generatedAtISO8601: String
    public let source: String
    public let algorithm: String
    public let similarityThresholdPercent: Int
    public let matchRotations: Bool
    public let protectFavorites: Bool
    public let scannedAssetCount: Int
    public let duplicateGroupCount: Int
    public let stageableCandidateCount: Int
    public let reclaimableBytes: Int64
}

public struct DuplicateReportItem: Codable, Equatable, Sendable {
    public let groupIndex: Int
    public let groupID: String
    public let matchTier: String
    public let similarityPercent: Int
    public let assetID: String
    public let filename: String
    public let disposition: DuplicateCandidateDisposition
    public let format: String
    public let mediaKind: String
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let byteSize: Int64
    public let durationSeconds: Double
    public let creationDateISO8601: String?
    public let isFavorite: Bool
    public let inProtectedAlbum: Bool
    public let hasLocation: Bool
    public let localPath: String?
}

public struct DuplicateReportGroup: Codable, Equatable, Sendable {
    public let groupIndex: Int
    public let groupID: String
    public let matchTier: String
    public let similarityPercent: Int
    public let keeperID: String
    public let reclaimableBytes: Int64
    public let items: [DuplicateReportItem]
}

public struct DuplicateExportReport: Codable, Equatable, Sendable {
    public let summary: DuplicateReportSummary
    public let groups: [DuplicateReportGroup]
}

public enum DuplicateReportExporter {
    public static func buildReport(
        groups: [DuplicateGroup],
        source: String,
        algorithm: PerceptualAlgorithm,
        similarityThresholdPercent: Int,
        matchRotations: Bool,
        protectFavorites: Bool,
        scannedAssetCount: Int,
        preferredKeeperIDs: Set<String> = [],
        excludedAssetIDs: Set<String> = [],
        stagedAssetIDs: Set<String> = [],
        generatedAt: Date = Date()
    ) -> DuplicateExportReport {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let generatedAtText = iso.string(from: generatedAt)

        var totalStageable = 0
        var totalReclaimable: Int64 = 0
        var reportGroups: [DuplicateReportGroup] = []
        reportGroups.reserveCapacity(groups.count)

        for (zeroIdx, group) in groups.enumerated() {
            let groupIndex = zeroIdx + 1
            let activeKeeperID: String = {
                if let preferred = group.assets.first(where: { preferredKeeperIDs.contains($0.id) && !$0.isCorrupt }) {
                    return preferred.id
                }
                return group.keeperID
            }()

            var groupReclaimable: Int64 = 0
            var items: [DuplicateReportItem] = []
            items.reserveCapacity(group.assets.count)

            for asset in group.assets {
                let disposition: DuplicateCandidateDisposition
                if asset.id == activeKeeperID {
                    disposition = .keeper
                } else if stagedAssetIDs.contains(asset.id) {
                    disposition = .staged
                } else if asset.inProtectedAlbum || (protectFavorites && asset.isFavorite) {
                    disposition = .protected
                } else if excludedAssetIDs.contains(asset.id) {
                    disposition = .skipped
                } else {
                    disposition = .stage
                    totalStageable += 1
                    let bytes = max(0, asset.byteSize)
                    groupReclaimable += bytes
                    totalReclaimable += bytes
                }

                items.append(DuplicateReportItem(
                    groupIndex: groupIndex,
                    groupID: group.id,
                    matchTier: group.matchTier.rawValue,
                    similarityPercent: group.similarityPercent,
                    assetID: asset.id,
                    filename: asset.filename,
                    disposition: disposition,
                    format: asset.formatLabel,
                    mediaKind: asset.mediaKind.rawValue,
                    pixelWidth: asset.pixelWidth,
                    pixelHeight: asset.pixelHeight,
                    byteSize: asset.byteSize,
                    durationSeconds: asset.duration,
                    creationDateISO8601: asset.creationDate.map { iso.string(from: $0) },
                    isFavorite: asset.isFavorite,
                    inProtectedAlbum: asset.inProtectedAlbum,
                    hasLocation: asset.hasLocation,
                    localPath: asset.localFileURL?.path
                ))
            }

            reportGroups.append(DuplicateReportGroup(
                groupIndex: groupIndex,
                groupID: group.id,
                matchTier: group.matchTier.rawValue,
                similarityPercent: group.similarityPercent,
                keeperID: activeKeeperID,
                reclaimableBytes: groupReclaimable,
                items: items
            ))
        }

        let summary = DuplicateReportSummary(
            generatedAtISO8601: generatedAtText,
            source: source,
            algorithm: algorithm.rawValue,
            similarityThresholdPercent: similarityThresholdPercent,
            matchRotations: matchRotations,
            protectFavorites: protectFavorites,
            scannedAssetCount: scannedAssetCount,
            duplicateGroupCount: groups.count,
            stageableCandidateCount: totalStageable,
            reclaimableBytes: totalReclaimable
        )
        return DuplicateExportReport(summary: summary, groups: reportGroups)
    }

    public static func encodeJSON(_ report: DuplicateExportReport) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(report)
    }

    public static func encodeCSV(_ report: DuplicateExportReport) -> Data {
        let header = [
            "group_index",
            "group_id",
            "match_tier",
            "similarity_percent",
            "disposition",
            "filename",
            "format",
            "media_kind",
            "pixel_width",
            "pixel_height",
            "byte_size",
            "duration_seconds",
            "creation_date",
            "is_favorite",
            "in_protected_album",
            "has_gps",
            "asset_id",
            "local_path",
        ].joined(separator: ",")

        var rows: [String] = [header]
        for group in report.groups {
            for item in group.items {
                let cols: [String] = [
                    String(item.groupIndex),
                    escapeCSVCell(item.groupID, preventFormulaInjection: true),
                    escapeCSVCell(item.matchTier, preventFormulaInjection: false),
                    String(item.similarityPercent),
                    item.disposition.rawValue,
                    escapeCSVCell(item.filename, preventFormulaInjection: true),
                    escapeCSVCell(item.format, preventFormulaInjection: false),
                    escapeCSVCell(item.mediaKind, preventFormulaInjection: false),
                    String(item.pixelWidth),
                    String(item.pixelHeight),
                    String(item.byteSize),
                    item.durationSeconds > 0 ? String(format: "%.2f", item.durationSeconds) : "0",
                    escapeCSVCell(item.creationDateISO8601 ?? "", preventFormulaInjection: false),
                    item.isFavorite ? "true" : "false",
                    item.inProtectedAlbum ? "true" : "false",
                    item.hasLocation ? "true" : "false",
                    escapeCSVCell(item.assetID, preventFormulaInjection: true),
                    escapeCSVCell(item.localPath ?? "", preventFormulaInjection: true),
                ]
                rows.append(cols.joined(separator: ","))
            }
        }
        let joined = rows.joined(separator: "\r\n") + "\r\n"
        return Data(joined.utf8)
    }

    private static func escapeCSVCell(_ raw: String, preventFormulaInjection: Bool) -> String {
        guard !raw.isEmpty else { return "" }
        var value = raw
        if preventFormulaInjection, let first = value.first,
           first == "=" || first == "+" || first == "-" || first == "@" || first == "\t" || first == "\r"
        {
            value = "'" + value
        }
        let needsQuotes = value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r")
        if needsQuotes {
            let doubled = value.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(doubled)\""
        }
        return value
    }
}
