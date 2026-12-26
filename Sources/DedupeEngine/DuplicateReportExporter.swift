import Foundation

public enum DuplicateReportFormat: String, CaseIterable, Identifiable, Sendable {
    case html = "HTML Contact Sheet (.html)"
    case json = "JSON (.json)"
    case csv = "CSV (.csv)"

    public var id: String { rawValue }

    public var fileExtension: String {
        switch self {
        case .html: return "html"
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
    public let scanElapsedSeconds: Double?
}

public struct DuplicateReportItem: Codable, Equatable, Sendable {
    public let groupIndex: Int
    public let groupID: String
    public let matchTier: String
    public let similarityPercent: Int
    public let assetID: String
    public let filename: String
    public let disposition: DuplicateCandidateDisposition
    public let decisionReason: String?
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
        timePreference: TimestampPreference = .oldest,
        scanElapsedSeconds: Double? = nil,
        generatedAt: Date = Date()
    ) -> DuplicateExportReport {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let generatedAtText = iso.string(from: generatedAt)
        let policy = KeepPolicy(protectFavorites: protectFavorites, timePreference: timePreference)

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
            let keeperAsset = group.assets.first(where: { $0.id == activeKeeperID })

            var groupReclaimable: Int64 = 0
            var items: [DuplicateReportItem] = []
            items.reserveCapacity(group.assets.count)

            for asset in group.assets {
                let disposition: DuplicateCandidateDisposition
                let reason: String?
                if asset.id == activeKeeperID {
                    disposition = .keeper
                    reason = "Elected group keeper"
                } else if stagedAssetIDs.contains(asset.id) {
                    disposition = .staged
                    reason = keeperAsset.map { policy.decisionReason(keeper: $0, over: asset) }
                } else if asset.inProtectedAlbum || (protectFavorites && asset.isFavorite) {
                    disposition = .protected
                    reason = asset.inProtectedAlbum ? "Locked in Protected Album" : "Locked Favorite"
                } else if excludedAssetIDs.contains(asset.id) {
                    disposition = .skipped
                    reason = "Skipped manually (keep both)"
                } else {
                    disposition = .stage
                    reason = keeperAsset.map { policy.decisionReason(keeper: $0, over: asset) }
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
                    decisionReason: reason,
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
            reclaimableBytes: totalReclaimable,
            scanElapsedSeconds: scanElapsedSeconds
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
            "decision_reason",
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
                    escapeCSVCell(item.decisionReason ?? "", preventFormulaInjection: true),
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

    /// Generates a self-contained offline archival HTML Contact-Sheet audit report with embedded JPEG proof
    /// thumbnails, KeepPolicy decision rationales, print-ready layout, and strict HTML escaping against XSS.
    public static func encodeHTML(
        _ report: DuplicateExportReport,
        thumbnailsByAssetID: [String: Data] = [:]
    ) -> Data {
        let s = report.summary
        let reclaimableText = ByteCountFormatter.string(fromByteCount: s.reclaimableBytes, countStyle: .file)
        let exactGroups = report.groups.filter { $0.matchTier == MatchTier.exactSHA256.rawValue }
        let visualGroups = report.groups.filter { $0.matchTier == MatchTier.perceptualImage.rawValue }
        let videoGroups = report.groups.filter { $0.matchTier == MatchTier.videoKeyframes.rawValue }
        let exactCount = exactGroups.count
        let visualCount = visualGroups.count
        let videoCount = videoGroups.count
        let exactBytes = exactGroups.reduce(Int64(0)) { $0 + $1.reclaimableBytes }
        let visualBytes = visualGroups.reduce(Int64(0)) { $0 + $1.reclaimableBytes }
        let videoBytes = videoGroups.reduce(Int64(0)) { $0 + $1.reclaimableBytes }
        let totalTierBytes = max(1, exactBytes + visualBytes + videoBytes)
        let exactPct = Int((Double(exactBytes) / Double(totalTierBytes) * 100.0).rounded())
        let visualPct = Int((Double(visualBytes) / Double(totalTierBytes) * 100.0).rounded())
        let videoPct = max(0, 100 - exactPct - visualPct)

        let throughputCell: String
        if let secs = s.scanElapsedSeconds, secs > 0.001, s.scannedAssetCount > 0 {
            let rate = Int((Double(s.scannedAssetCount) / secs).rounded())
            throughputCell = "\(rate.formatted()) items/s (\(String(format: "%.2fs", secs)))"
        } else {
            throughputCell = "Local offline scan"
        }

        var html = """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0">
        <meta name="color-scheme" content="light dark">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; script-src 'unsafe-inline';">
        <title>Archival Duplicate Contact Sheet — apple-photos-dedupe</title>
        <style>
          :root {
            --bg-light: #f6f3eb;
            --bg-dark: #161513;
            --surface-light: #fcfaf5;
            --surface-dark: #1f1d1a;
            --well-light: #ede8dc;
            --well-dark: #12110f;
            --text-light: #1e1c18;
            --text-dark: #f2eee6;
            --secondary-light: #575248;
            --secondary-dark: #b3aba0;
            --muted-light: #7a7367;
            --muted-dark: #8c857b;
            --border-light: rgba(30, 28, 24, 0.14);
            --border-dark: rgba(242, 238, 230, 0.14);
            --accent-light: #2d6a4f;
            --accent-dark: #74c69d;
            --on-accent-light: #ffffff;
            --on-accent-dark: #0c1f17;
            --accent-soft-light: rgba(45, 106, 79, 0.11);
            --accent-soft-dark: rgba(116, 198, 157, 0.14);
            --warn-bg-light: rgba(161, 88, 12, 0.12);
            --warn-bg-dark: rgba(234, 179, 8, 0.16);
            --warn-ink-light: #854d0e;
            --warn-ink-dark: #fde047;

            --bg: var(--bg-light);
            --surface: var(--surface-light);
            --well: var(--well-light);
            --text: var(--text-light);
            --secondary: var(--secondary-light);
            --muted: var(--muted-light);
            --border: var(--border-light);
            --accent: var(--accent-light);
            --on-accent: var(--on-accent-light);
            --accent-soft: var(--accent-soft-light);
            --warn-bg: var(--warn-bg-light);
            --warn-ink: var(--warn-ink-light);

            @media (prefers-color-scheme: dark) {
              --bg: var(--bg-dark);
              --surface: var(--surface-dark);
              --well: var(--well-dark);
              --text: var(--text-dark);
              --secondary: var(--secondary-dark);
              --muted: var(--muted-dark);
              --border: var(--border-dark);
              --accent: var(--accent-dark);
              --on-accent: var(--on-accent-dark);
              --accent-soft: var(--accent-soft-dark);
              --warn-bg: var(--warn-bg-dark);
              --warn-ink: var(--warn-ink-dark);
            }

            @supports (color: light-dark(white, black)) {
              --bg: light-dark(var(--bg-light), var(--bg-dark));
              --surface: light-dark(var(--surface-light), var(--surface-dark));
              --well: light-dark(var(--well-light), var(--well-dark));
              --text: light-dark(var(--text-light), var(--text-dark));
              --secondary: light-dark(var(--secondary-light), var(--secondary-dark));
              --muted: light-dark(var(--muted-light), var(--muted-dark));
              --border: light-dark(var(--border-light), var(--border-dark));
              --accent: light-dark(var(--accent-light), var(--accent-dark));
              --on-accent: light-dark(var(--on-accent-light), var(--on-accent-dark));
              --accent-soft: light-dark(var(--accent-soft-light), var(--accent-soft-dark));
              --warn-bg: light-dark(var(--warn-bg-light), var(--warn-bg-dark));
              --warn-ink: light-dark(var(--warn-ink-light), var(--warn-ink-dark));
            }

            color-scheme: light dark;
            accent-color: var(--accent);
            --font-serif: "New York", "Iowan Old Style", Georgia, serif;
            --font-sans: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif;
            --font-mono: ui-monospace, "SF Mono", Menlo, Monaco, monospace;
          }

          * { box-sizing: border-box; }
          body {
            margin: 0;
            background: var(--bg);
            color: var(--text);
            font-family: var(--font-sans);
            font-size: 14px;
            line-height: 1.55;
            -webkit-font-smoothing: antialiased;
          }
          .sheet { max-width: 1180px; margin: 0 auto; padding: 32px 24px 72px; }
          .masthead {
            display: flex; flex-wrap: wrap; align-items: baseline; justify-content: space-between;
            gap: 12px; padding-bottom: 16px; border-bottom: 2px solid var(--border);
          }
          .masthead h1 {
            margin: 0; font-family: var(--font-serif); font-size: 28px; font-weight: 500;
            letter-spacing: -0.015em;
          }
          .stamp {
            font-family: var(--font-mono); font-size: 12px; color: var(--muted);
            font-variant-numeric: tabular-nums;
          }
          .ledger {
            display: grid; grid-template-columns: repeat(auto-fit, minmax(170px, 1fr));
            gap: 12px; margin: 20px 0 24px;
          }
          .stat {
            background: var(--surface); border: 1px solid var(--border); border-radius: 8px;
            padding: 12px 14px;
          }
          .stat-label { font-size: 12px; color: var(--muted); }
          .stat-val {
            margin-top: 4px; font-family: var(--font-mono); font-size: 18px; font-weight: 600;
            font-variant-numeric: tabular-nums;
          }
          .stat-val.accent { color: var(--accent); }
          .controls {
            display: flex; flex-wrap: wrap; align-items: center; gap: 10px;
            margin-bottom: 24px; padding: 12px; border-radius: 8px;
            background: var(--surface); border: 1px solid var(--border);
          }
          .filter-btn {
            height: 32px; padding: 0 12px; border-radius: 6px; border: 1px solid var(--border);
            background: transparent; color: var(--secondary); font-size: 13px; cursor: pointer;
          }
          .filter-btn[aria-pressed="true"] {
            background: var(--accent); color: var(--on-accent); border-color: var(--accent);
            font-weight: 500;
          }
          .search-box {
            margin-left: auto; height: 32px; padding: 0 10px; min-width: 220px;
            border-radius: 6px; border: 1px solid var(--border); background: var(--bg);
            color: var(--text); font-family: var(--font-mono); font-size: 12px;
          }
          .group-sheet {
            background: var(--surface); border: 1px solid var(--border); border-radius: 10px;
            padding: 16px; margin-bottom: 20px; break-inside: avoid;
          }
          .group-head {
            display: flex; flex-wrap: wrap; align-items: baseline; justify-content: space-between;
            gap: 8px; padding-bottom: 12px; margin-bottom: 14px; border-bottom: 1px solid var(--border);
          }
          .group-title { font-family: var(--font-serif); font-size: 17px; font-weight: 500; }
          .group-meta { font-family: var(--font-mono); font-size: 12px; color: var(--muted); font-variant-numeric: tabular-nums; }
          .frames {
            display: grid; grid-template-columns: repeat(auto-fill, minmax(250px, 1fr)); gap: 14px;
          }
          .frame {
            border: 1px solid var(--border); border-radius: 8px; padding: 10px; background: var(--bg);
            display: flex; flex-direction: column; gap: 8px;
          }
          .frame.keeper { border: 2px solid var(--accent); background: var(--surface); }
          .frame-num {
            display: flex; justify-content: space-between; align-items: center;
            font-family: var(--font-mono); font-size: 11px; color: var(--muted);
          }
          .thumb-box {
            aspect-ratio: 4 / 3; border-radius: 5px; overflow: hidden; background: var(--well);
            display: flex; align-items: center; justify-content: center;
            font-family: var(--font-mono); font-size: 11px; color: var(--muted);
          }
          .thumb-box img { width: 100%; height: 100%; object-fit: cover; display: block; }
          .fname {
            font-family: var(--font-mono); font-size: 12px; font-weight: 600;
            overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
          }
          .exif {
            font-family: var(--font-mono); font-size: 11px; color: var(--secondary);
            font-variant-numeric: tabular-nums;
          }
          .reason { font-size: 12px; color: var(--secondary); }
          .badge {
            display: inline-block; padding: 2px 7px; border-radius: 4px; font-size: 11px;
            font-weight: 600; font-family: var(--font-mono);
          }
          .badge-keeper { background: var(--accent); color: var(--on-accent); }
          .badge-stage { background: var(--warn-bg); color: var(--warn-ink); }
          .badge-other { background: var(--well); color: var(--secondary); border: 1px solid var(--border); }
          .table-wrap { overflow-x: auto; border: 1px solid var(--border); border-radius: 8px; background: var(--surface); }
          table { width: 100%; border-collapse: collapse; font-size: 12px; font-family: var(--font-mono); }
          th, td { padding: 8px 10px; border-bottom: 1px solid var(--border); text-align: left; }
          th { background: var(--well); color: var(--secondary); }
          .tier-bar-wrap {
            margin: 0 0 20px; padding: 12px 14px; border-radius: 8px;
            background: var(--surface); border: 1px solid var(--border);
          }
          .tier-bar-head {
            display: flex; flex-wrap: wrap; justify-content: space-between; gap: 8px;
            font-family: var(--font-mono); font-size: 11px; color: var(--secondary); margin-bottom: 8px;
          }
          .tier-bar {
            display: flex; height: 8px; border-radius: 4px; overflow: hidden; background: var(--well); gap: 2px;
          }
          .tier-seg-exact { background: var(--accent); }
          .tier-seg-visual { background: var(--warn-ink); }
          .tier-seg-video { background: var(--muted); }
          .compare-btn {
            align-self: flex-start; margin-top: 2px; height: 24px; padding: 0 8px;
            border-radius: 5px; border: 1px solid var(--border); background: var(--surface);
            color: var(--text); font-family: var(--font-mono); font-size: 11px; cursor: pointer;
          }
          .compare-btn:hover { border-color: var(--accent); color: var(--accent); }
          .print-btn {
            height: 32px; padding: 0 12px; border-radius: 6px; border: 1px solid var(--border);
            background: var(--bg); color: var(--text); font-size: 12px; cursor: pointer;
          }
          .print-btn:hover { border-color: var(--accent); color: var(--accent); }
          .visible-count {
            font-family: var(--font-mono); font-size: 11px; color: var(--muted); font-variant-numeric: tabular-nums;
          }
          dialog.loupe-modal {
            width: min(980px, 94vw); padding: 0; border: 1px solid var(--border); border-radius: 12px;
            background: var(--surface); color: var(--text); box-shadow: 0 24px 64px rgba(0,0,0,0.45);
          }
          dialog.loupe-modal::backdrop { background: rgba(16, 15, 14, 0.78); }
          .loupe-head, .loupe-foot {
            display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 10px;
            padding: 12px 16px; background: var(--bg); border-bottom: 1px solid var(--border);
          }
          .loupe-foot { border-bottom: 0; border-top: 1px solid var(--border); font-family: var(--font-mono); font-size: 11px; color: var(--secondary); }
          .loupe-stage {
            position: relative; aspect-ratio: 16 / 10; background: #100f0e; overflow: hidden; --wipe: 50%;
          }
          .loupe-stage img { position: absolute; inset: 0; width: 100%; height: 100%; object-fit: contain; }
          .loupe-keeper-img { clip-path: inset(0 calc(100% - var(--wipe)) 0 0); }
          .loupe-curtain {
            position: absolute; top: 0; bottom: 0; left: var(--wipe); width: 2px; background: var(--accent);
            transform: translateX(-1px); pointer-events: none;
          }
          .loupe-stage.blink-cand .loupe-keeper-img,
          .loupe-stage.blink-cand .loupe-curtain { opacity: 0; }
          .loupe-stage.blink-keep .loupe-keeper-img { clip-path: none; }
          .loupe-stage.blink-keep .loupe-curtain { opacity: 0; }
          .report-footer {
            margin-top: 32px; padding-top: 16px; border-top: 1px solid var(--border);
            font-family: var(--font-mono); font-size: 11px; color: var(--muted);
          }
          @media (forced-colors: active) {
            .group-sheet, .frame, .stat, .controls, .filter-btn { border: 1px solid CanvasText; }
            .frame.keeper, .filter-btn[aria-pressed="true"] { outline: 2px solid Highlight; }
          }
          @media print {
            .controls, .compare-btn, dialog { display: none !important; }
            body { background: #ffffff; color: #111111; }
            .sheet { max-width: none; padding: 0; }
          }
        </style>
        </head>
        <body>
        <div class="sheet">
          <header class="masthead">
            <div>
              <h1>Archival Duplicate Contact Sheet</h1>
              <div class="stamp">Source: \(escapeHTML(s.source)) &middot; Engine: \(escapeHTML(s.algorithm)) at \(s.similarityThresholdPercent)% &middot; Rotations: \(s.matchRotations ? "On" : "Off") &middot; Favorites Protected: \(s.protectFavorites ? "On" : "Off")</div>
            </div>
            <div class="stamp">Generated \(escapeHTML(s.generatedAtISO8601))</div>
          </header>

          <section class="ledger" aria-label="Audit summary">
            <div class="stat"><div class="stat-label">Items scanned</div><div class="stat-val">\(s.scannedAssetCount.formatted())</div></div>
            <div class="stat"><div class="stat-label">Duplicate groups</div><div class="stat-val">\(s.duplicateGroupCount.formatted())</div></div>
            <div class="stat"><div class="stat-label">Candidates to stage</div><div class="stat-val">\(s.stageableCandidateCount.formatted())</div></div>
            <div class="stat"><div class="stat-label">Reclaimable space</div><div class="stat-val accent">\(escapeHTML(reclaimableText))</div></div>
            <div class="stat"><div class="stat-label">Scan throughput</div><div class="stat-val">\(escapeHTML(throughputCell))</div></div>
          </section>

          \(s.reclaimableBytes > 0 ? """
          <section class="tier-bar-wrap" aria-label="Storage breakdown by match tier">
            <div class="tier-bar-head">
              <span>Exact SHA-256: \(escapeHTML(ByteCountFormatter.string(fromByteCount: exactBytes, countStyle: .file))) (\(exactPct)%)</span>
              <span>Perceptual: \(escapeHTML(ByteCountFormatter.string(fromByteCount: visualBytes, countStyle: .file))) (\(visualPct)%)</span>
              <span>Video: \(escapeHTML(ByteCountFormatter.string(fromByteCount: videoBytes, countStyle: .file))) (\(videoPct)%)</span>
            </div>
            <div class="tier-bar">
              <div class="tier-seg-exact" style="width:\(exactPct)%"></div>
              <div class="tier-seg-visual" style="width:\(visualPct)%"></div>
              <div class="tier-seg-video" style="width:\(videoPct)%"></div>
            </div>
          </section>
          """ : "")

          <div class="controls" role="region" aria-label="Filter groups">
            <button type="button" class="filter-btn" data-tier="all" aria-pressed="true">All (\(report.groups.count))</button>
            <button type="button" class="filter-btn" data-tier="exact" aria-pressed="false">Exact (\(exactCount))</button>
            <button type="button" class="filter-btn" data-tier="visual" aria-pressed="false">Perceptual (\(visualCount))</button>
            <button type="button" class="filter-btn" data-tier="video" aria-pressed="false">Video (\(videoCount))</button>
            <span class="visible-count" id="visible-count">Showing \(report.groups.count) of \(report.groups.count)</span>
            <input type="search" id="search-input" class="search-box" placeholder="Filter by filename" aria-label="Filter groups by filename">
            <button type="button" class="print-btn" id="print-btn">Print / PDF</button>
          </div>

          <main id="groups-root">
        """

        let visualCardLimit = 250
        for (gOffset, group) in report.groups.enumerated() {
            let tierKey: String
            if group.matchTier == MatchTier.exactSHA256.rawValue {
                tierKey = "exact"
            } else if group.matchTier == MatchTier.videoKeyframes.rawValue {
                tierKey = "video"
            } else {
                tierKey = "visual"
            }
            let searchBlob = group.items.map(\.filename).joined(separator: " ").lowercased()
            let groupReclaim = ByteCountFormatter.string(fromByteCount: group.reclaimableBytes, countStyle: .file)
            let keeperItem = group.items.first(where: { $0.disposition == .keeper })
            let keeperThumbPresent = keeperItem.flatMap { thumbnailsByAssetID[$0.assetID] }.map { !$0.isEmpty } ?? false

            if gOffset < visualCardLimit {
                html += """
                  <article class="group-sheet" data-tier="\(tierKey)" data-search="\(escapeHTML(searchBlob))">
                    <div class="group-head">
                      <div class="group-title">Sheet #\(String(format: "%03d", group.groupIndex)) &middot; \(escapeHTML(group.matchTier))</div>
                      <div class="group-meta">\(group.similarityPercent)% match &middot; \(group.items.count) frames &middot; \(escapeHTML(groupReclaim)) reclaimable</div>
                    </div>
                    <div class="frames">
                """

                for (fIdx, item) in group.items.enumerated() {
                    let isKeeper = (item.disposition == .keeper)
                    let badgeClass: String
                    let badgeText: String
                    switch item.disposition {
                    case .keeper: badgeClass = "badge-keeper"; badgeText = "✓ KEEP"
                    case .stage: badgeClass = "badge-stage"; badgeText = "STAGE"
                    case .staged: badgeClass = "badge-other"; badgeText = "STAGED"
                    case .protected: badgeClass = "badge-other"; badgeText = "LOCKED"
                    case .skipped: badgeClass = "badge-other"; badgeText = "SKIPPED"
                    }

                    let hasThumb = (thumbnailsByAssetID[item.assetID]?.isEmpty == false)
                    let thumbMarkup: String
                    if let jpegData = thumbnailsByAssetID[item.assetID], !jpegData.isEmpty {
                        let b64 = jpegData.base64EncodedString()
                        thumbMarkup = "<img src=\"data:image/jpeg;base64,\(b64)\" alt=\"\(escapeHTML(item.filename))\" loading=\"lazy\">"
                    } else {
                        thumbMarkup = "<span>\(escapeHTML(item.format)) &middot; \(item.pixelWidth)&times;\(item.pixelHeight)</span>"
                    }

                    var metaParts: [String] = ["\(item.pixelWidth)×\(item.pixelHeight)", item.format]
                    if item.byteSize > 0 {
                        metaParts.append(ByteCountFormatter.string(fromByteCount: item.byteSize, countStyle: .file))
                    }
                    if item.isFavorite { metaParts.append("Favorite") }
                    if item.hasLocation { metaParts.append("GPS") }

                    let reasonLine = item.decisionReason.map { "<div class=\"reason\">\(escapeHTML($0))</div>" } ?? ""
                    let compareButton = (!isKeeper && hasThumb && keeperThumbPresent)
                        ? "<button type=\"button\" class=\"compare-btn\" data-compare-cand=\"\(escapeHTML(item.filename))\" data-compare-reason=\"\(escapeHTML(item.decisionReason ?? ""))\">Split-Wipe Loupe</button>"
                        : ""
                    html += """
                      <div class="frame\(isKeeper ? " keeper" : "")">
                        <div class="frame-num"><span>FRAME \(String(format: "%02d", fIdx + 1))</span><span class="badge \(badgeClass)">\(badgeText)</span></div>
                        <div class="thumb-box">\(thumbMarkup)</div>
                        <div class="fname" title="\(escapeHTML(item.filename))">\(escapeHTML(item.filename))</div>
                        <div class="exif">\(escapeHTML(metaParts.joined(separator: " · ")))</div>
                        \(reasonLine)
                        \(compareButton)
                      </div>
                    """
                }
                html += "    </div>\n  </article>\n"
            }
        }

        if report.groups.count > visualCardLimit {
            html += """
              <section class="group-sheet" id="overflow-section">
                <div class="group-head">
                  <div class="group-title">Additional Groups (#\(visualCardLimit + 1)&ndash;#\(report.groups.count))</div>
                  <div class="group-meta">Tabular index (export JSON or CSV for full programmatic processing)</div>
                </div>
                <div class="table-wrap">
                  <table>
                    <thead><tr><th>Sheet</th><th>Tier</th><th>Sim</th><th>Role</th><th>Filename</th><th>Format</th><th>Pixels</th><th>Size</th><th>Reason</th></tr></thead>
                    <tbody>
            """
            for group in report.groups.dropFirst(visualCardLimit) {
                let tierKey: String
                if group.matchTier == MatchTier.exactSHA256.rawValue {
                    tierKey = "exact"
                } else if group.matchTier == MatchTier.videoKeyframes.rawValue {
                    tierKey = "video"
                } else {
                    tierKey = "visual"
                }
                let searchBlob = group.items.map(\.filename).joined(separator: " ").lowercased()
                for item in group.items {
                    let sizeText = item.byteSize > 0 ? ByteCountFormatter.string(fromByteCount: item.byteSize, countStyle: .file) : "—"
                    html += "<tr class=\"overflow-row\" data-group=\"\(group.groupIndex)\" data-tier=\"\(tierKey)\" data-search=\"\(escapeHTML(searchBlob))\"><td>#\(group.groupIndex)</td><td>\(escapeHTML(group.matchTier))</td><td>\(group.similarityPercent)%</td><td>\(escapeHTML(item.disposition.rawValue))</td><td>\(escapeHTML(item.filename))</td><td>\(escapeHTML(item.format))</td><td>\(item.pixelWidth)&times;\(item.pixelHeight)</td><td>\(escapeHTML(sizeText))</td><td>\(escapeHTML(item.decisionReason ?? ""))</td></tr>\n"
                }
            }
            html += "</tbody></table></div></section>\n"
        }

        html += """
          </main>
          <footer class="report-footer">Generated offline by apple-photos-dedupe (MIT License, independent open-source macOS utility, not affiliated with Apple Inc.). Verify staged albums or Trash before permanent deletion.</footer>
        </div>
        <dialog class="loupe-modal" id="loupe-dialog" aria-label="Split-wipe optical comparison">
          <div class="loupe-head">
            <strong id="loupe-title">Optical Loupe</strong>
            <div style="display:flex;align-items:center;gap:10px;">
              <label style="font-family:var(--font-mono);font-size:11px;">Wipe <input type="range" id="loupe-wipe" min="5" max="95" value="50"></label>
              <button type="button" class="print-btn" id="loupe-blink">Blink</button>
              <button type="button" class="print-btn" id="loupe-close">Close</button>
            </div>
          </div>
          <div class="loupe-stage" id="loupe-stage">
            <img id="loupe-cand-img" alt="Candidate proof">
            <img id="loupe-keep-img" class="loupe-keeper-img" alt="Keeper proof">
            <div class="loupe-curtain" aria-hidden="true"></div>
          </div>
          <div class="loupe-foot">
            <span id="loupe-reason"></span>
            <span>Left: Keeper &middot; Right: Candidate</span>
          </div>
        </dialog>
        <script>
          (() => {
            let activeTier = "all";
            const totalGroups = \(report.groups.count);
            const buttons = document.querySelectorAll(".filter-btn");
            const search = document.getElementById("search-input");
            const sheets = document.querySelectorAll("article.group-sheet");
            const overflowRows = document.querySelectorAll("tr.overflow-row");
            const overflowSection = document.getElementById("overflow-section");
            const visibleCountEl = document.getElementById("visible-count");
            const printBtn = document.getElementById("print-btn");

            const apply = () => {
              const q = (search.value || "").trim().toLowerCase();
              let shown = 0;
              sheets.forEach((el) => {
                const ok = (activeTier === "all" || el.dataset.tier === activeTier) && (!q || (el.dataset.search || "").includes(q));
                el.hidden = !ok;
                if (ok) shown += 1;
              });
              const matchedOverflow = new Set();
              overflowRows.forEach((row) => {
                const ok = (activeTier === "all" || row.dataset.tier === activeTier) && (!q || (row.dataset.search || "").includes(q));
                row.hidden = !ok;
                if (ok) matchedOverflow.add(row.dataset.group);
              });
              shown += matchedOverflow.size;
              if (overflowSection) overflowSection.hidden = matchedOverflow.size === 0;
              if (visibleCountEl) visibleCountEl.textContent = `Showing ${shown} of ${totalGroups}`;
            };

            buttons.forEach((btn) => {
              btn.addEventListener("click", () => {
                activeTier = btn.dataset.tier;
                buttons.forEach((b) => b.setAttribute("aria-pressed", String(b === btn)));
                apply();
              });
            });
            search.addEventListener("input", apply);
            if (printBtn) printBtn.addEventListener("click", () => window.print());

            const dlg = document.getElementById("loupe-dialog");
            const stage = document.getElementById("loupe-stage");
            const keepImg = document.getElementById("loupe-keep-img");
            const candImg = document.getElementById("loupe-cand-img");
            const titleEl = document.getElementById("loupe-title");
            const reasonEl = document.getElementById("loupe-reason");
            const wipeInput = document.getElementById("loupe-wipe");
            const blinkBtn = document.getElementById("loupe-blink");
            const closeBtn = document.getElementById("loupe-close");
            let blinkState = 0;

            document.querySelectorAll(".compare-btn").forEach((btn) => {
              btn.addEventListener("click", () => {
                const sheet = btn.closest("article.group-sheet");
                const frame = btn.closest(".frame");
                const kImg = sheet ? sheet.querySelector(".frame.keeper .thumb-box img") : null;
                const cImg = frame ? frame.querySelector(".thumb-box img") : null;
                if (!kImg || !cImg || !dlg) return;
                keepImg.src = kImg.src;
                candImg.src = cImg.src;
                const kName = (sheet.querySelector(".frame.keeper .fname")?.textContent || "Keeper").trim();
                const cName = btn.dataset.compareCand || "Candidate";
                titleEl.textContent = `${kName} vs ${cName}`;
                reasonEl.textContent = btn.dataset.compareReason || "";
                blinkState = 0;
                stage.classList.remove("blink-cand", "blink-keep");
                wipeInput.value = "50";
                stage.style.setProperty("--wipe", "50%");
                dlg.showModal();
              });
            });

            if (wipeInput) {
              wipeInput.addEventListener("input", () => {
                blinkState = 0;
                stage.classList.remove("blink-cand", "blink-keep");
                stage.style.setProperty("--wipe", `${wipeInput.value}%`);
              });
            }
            if (blinkBtn) {
              blinkBtn.addEventListener("click", () => {
                blinkState = (blinkState + 1) % 3;
                stage.classList.remove("blink-cand", "blink-keep");
                if (blinkState === 1) stage.classList.add("blink-cand");
                else if (blinkState === 2) stage.classList.add("blink-keep");
              });
            }
            if (closeBtn && dlg) closeBtn.addEventListener("click", () => dlg.close());
          })();
        </script>
        </body>
        </html>
        """
        return Data(html.utf8)
    }

    private static func escapeHTML(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for ch in raw {
            switch ch {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            case "'": out.append("&#39;")
            default: out.append(ch)
            }
        }
        return out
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
