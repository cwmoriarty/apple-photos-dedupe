import AppKit
import AVFoundation
import DedupeEngine
import Foundation
import ImageIO
import Observation
import Photos
import UniformTypeIdentifiers

public enum ScanSourceMode: String, CaseIterable, Identifiable {
    case photosLibrary = "Apple Photos"
    case localFolder = "Local Folder"

    public var id: String { rawValue }
}

public enum GroupSortOrder: String, CaseIterable, Identifiable {
    case reclaimableBytes = "Reclaimable Size"
    case similarity = "Highest Similarity"
    case itemCount = "Most Items"
    case newestDate = "Newest Capture"

    public var id: String { rawValue }
}

public enum GroupFilterMode: String, CaseIterable, Identifiable {
    case all = "All"
    case exact = "Exact"
    case visual = "Visual"
    case video = "Video"
    case unstaged = "Unstaged"

    public var id: String { rawValue }
}

@MainActor
@Observable
final class ScanViewModel {
    private enum PrefKey {
        static let sourceMode = "pd.sourceMode"
        static let algorithm = "pd.algorithm"
        static let similarity = "pd.similarity"
        static let matchRotations = "pd.matchRotations"
        static let protectFavorites = "pd.protectFavorites"
        static let allowICloudDownloads = "pd.allowICloudDownloads"
        static let timePreference = "pd.timePreference"
        static let sortOrder = "pd.sortOrder"
    }

    // MARK: - User Settings
    var sourceMode: ScanSourceMode = .photosLibrary {
        didSet {
            UserDefaults.standard.set(sourceMode.rawValue, forKey: PrefKey.sourceMode)
            if oldValue != sourceMode {
                resetResults()
            }
        }
    }
    var selectedFolderURL: URL?
    var algorithm: PerceptualAlgorithm = .pHash {
        didSet {
            if oldValue != .visionFeaturePrint {
                lastNonVisionAlgorithm = oldValue
            }
            UserDefaults.standard.set(algorithm.rawValue, forKey: PrefKey.algorithm)
            handleAlgorithmChange()
        }
    }
    var similarity: Double = 92 {
        didSet {
            UserDefaults.standard.set(similarity, forKey: PrefKey.similarity)
            scheduleRecluster(debounced: true)
        }
    }
    var matchRotations: Bool = true {
        didSet {
            UserDefaults.standard.set(matchRotations, forKey: PrefKey.matchRotations)
            scheduleRecluster(debounced: false)
        }
    }
    var protectFavorites: Bool = true {
        didSet {
            UserDefaults.standard.set(protectFavorites, forKey: PrefKey.protectFavorites)
            scheduleRecluster(debounced: false)
        }
    }
    var allowICloudDownloads: Bool = false {
        didSet {
            UserDefaults.standard.set(allowICloudDownloads, forKey: PrefKey.allowICloudDownloads)
            if oldValue != allowICloudDownloads {
                enrichmentAttemptedIDs.removeAll()
            }
        }
    }
    var timePreference: TimestampPreference = .oldest {
        didSet {
            UserDefaults.standard.set(timePreference.rawValue, forKey: PrefKey.timePreference)
            scheduleRecluster(debounced: false)
        }
    }
    var sortOrder: GroupSortOrder = .reclaimableBytes {
        didSet {
            UserDefaults.standard.set(sortOrder.rawValue, forKey: PrefKey.sortOrder)
            setGroups(sortGroups(groups))
        }
    }
    var protectedAlbumIDs: Set<String> = [] {
        didSet {
            Task { await refreshProtectedAlbumsAndRecluster() }
        }
    }

    // MARK: - Scan & Staging State
    private(set) var isScanning = false
    private(set) var isStaging = false
    private(set) var isExporting = false
    private(set) var progress: ScanProgress?
    private(set) var groups: [DuplicateGroup] = []
    private(set) var totalStageableCount: Int = 0
    private(set) var totalReclaimableBytes: Int64 = 0
    private(set) var scannedAssetCount = 0
    private(set) var cacheHitCount = 0
    private(set) var skippedICloudCount = 0
    private(set) var lastScanElapsedSeconds: Double = 0
    private(set) var hasCompletedScan = false
    private(set) var lastScanAllowedICloud: Bool?
    private(set) var availableAlbums: [UserAlbumInfo] = []

    var filterMode: GroupFilterMode = .all {
        didSet {
            ensureSelectionVisible()
        }
    }

    var searchQuery: String = "" {
        didSet {
            ensureSelectionVisible()
        }
    }

    private func ensureSelectionVisible() {
        let rows = visibleGroups
        if let cur = selectedGroupID, !rows.contains(where: { $0.id == cur }) {
            selectedGroupID = rows.first?.id
        } else if selectedGroupID == nil {
            selectedGroupID = rows.first?.id
        }
    }

    var visibleGroups: [DuplicateGroup] {
        let tierFiltered: [DuplicateGroup]
        switch filterMode {
        case .all:
            tierFiltered = groups
        case .exact:
            tierFiltered = groups.filter { $0.matchTier == .exactSHA256 }
        case .visual:
            tierFiltered = groups.filter { $0.matchTier == .perceptualImage }
        case .video:
            tierFiltered = groups.filter { $0.matchTier == .videoKeyframes }
        case .unstaged:
            tierFiltered = groups.filter { !stageableAssets(for: $0).isEmpty }
        }
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return tierFiltered }
        return tierFiltered.filter { grp in
            grp.assets.contains { $0.filename.localizedCaseInsensitiveContains(trimmed) }
        }
    }

    func count(for filter: GroupFilterMode) -> Int {
        switch filter {
        case .all: return groups.count
        case .exact: return groups.reduce(0) { $0 + ($1.matchTier == .exactSHA256 ? 1 : 0) }
        case .visual: return groups.reduce(0) { $0 + ($1.matchTier == .perceptualImage ? 1 : 0) }
        case .video: return groups.reduce(0) { $0 + ($1.matchTier == .videoKeyframes ? 1 : 0) }
        case .unstaged: return groups.reduce(0) { $0 + (stageableAssets(for: $1).isEmpty ? 0 : 1) }
        }
    }

    var scanThroughputText: String? {
        guard hasCompletedScan, scannedAssetCount > 0, lastScanElapsedSeconds > 0.001 else { return nil }
        let rate = Int((Double(scannedAssetCount) / lastScanElapsedSeconds).rounded())
        return "\(rate.formatted())/s · \(String(format: "%.2fs", lastScanElapsedSeconds))"
    }

    /// Live scan rate and estimated time remaining for multi-second / large-library cold scans.
    var scanRateAndETAText: String? {
        guard isScanning, let p = progress, p.total > 0, p.completed >= 20, p.completed < p.total else {
            return nil
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - scanStartUptime
        guard elapsed >= 0.6 else { return nil }
        let rate = Double(p.completed) / elapsed
        guard rate >= 0.5 else { return nil }
        let remSec = Int((Double(p.total - p.completed) / rate).rounded())
        let etaText: String
        if remSec >= 60 {
            etaText = "~\(remSec / 60)m \(remSec % 60)s left"
        } else {
            etaText = "~\(max(1, remSec))s left"
        }
        return "\(Int(rate.rounded()).formatted())/s · \(etaText)"
    }

    var selectedGroupID: String? {
        didSet {
            if let id = selectedGroupID, let g = group(withID: id) {
                selectedAnchorAssetID = activeKeeperID(for: g)
                if sourceMode == .photosLibrary {
                    enrichSelectedGroupIfNeeded(g)
                }
            }
        }
    }

    /// Stores asset IDs explicitly elected as keepers by the user, surviving cluster membership adjustments when dragging the threshold slider.
    private(set) var preferredKeeperAssetIDs: Set<String> = []
    /// Stores individual candidate asset IDs the user chose to skip ("Keep Both").
    private(set) var excludedAssetIDs: Set<String> = []
    /// Stores asset IDs already staged to "Review Duplicates" in the current Apple Photos session.
    private(set) var stagedAssetIDs: Set<String> = []
    /// Stores the most recent Apple Photos staging batch so the user can reverse it in one click.
    private(set) var lastStagedAssetIDs: [String] = []

    var canUndoLastStage: Bool {
        sourceMode == .photosLibrary && !lastStagedAssetIDs.isEmpty && !isStaging
    }

    var statusBanner: String?
    var errorMessage: String?
    var photosAccessDenied = false
    private(set) var isLimitedPhotosAccess = false
    private(set) var isBackgroundEnriching = false
    var cacheStatsSummary = "Deletes cached local perceptual hashes on disk. Photos and albums are untouched."
    var loupeCandidate: CandidateAsset?
    var confirmTrashSelectedGroup = false
    var confirmClearCache = false
    var confirmVisionBackfill = false
    private(set) var pendingVisionBackfillCount = 0
    private(set) var isModalPanelOpen = false

    private var lastNonVisionAlgorithm: PerceptualAlgorithm = .pHash
    private var scanStartUptime: TimeInterval = 0
    private var enrichmentAttemptedIDs: Set<String> = []
    private var selectedAnchorAssetID: String?
    @ObservationIgnored private var cachedRecords: [ScannedItemRecord] = []
    @ObservationIgnored private var recordIndexByID: [String: Int] = [:]
    @ObservationIgnored private var groupIndexByID: [String: Int] = [:]
    private var protectedAlbumAssetIDs: Set<String> = []
    private var scanTask: Task<Void, Never>?
    private var reclusterTask: Task<Void, Never>?
    private var enrichGroupTask: Task<Void, Never>?
    private var backgroundEnrichTask: Task<Void, Never>?
    private var metadataHydrateTask: Task<Void, Never>?
    private var externalSyncTask: Task<Void, Never>?
    @ObservationIgnored private let cleanupBox = ResourceCleanupBox()

    private final class ResourceCleanupBox: @unchecked Sendable {
        private let lock = NSLock()
        private var photosObserver: PhotosChangeObserverBridge?
        private var scopedURL: URL?

        func setObserver(_ obs: PhotosChangeObserverBridge) {
            lock.lock()
            let old = photosObserver
            photosObserver = obs
            lock.unlock()
            if let old { PHPhotoLibrary.shared().unregisterChangeObserver(old) }
        }

        func hasObserver() -> Bool {
            lock.lock()
            let present = photosObserver != nil
            lock.unlock()
            return present
        }

        func setScopedURL(_ url: URL?) {
            lock.lock()
            let old = scopedURL
            scopedURL = nil
            lock.unlock()
            old?.stopAccessingSecurityScopedResource()
            if let url, url.startAccessingSecurityScopedResource() {
                lock.lock()
                scopedURL = url
                lock.unlock()
            }
        }

        deinit {
            if let obs = photosObserver {
                PHPhotoLibrary.shared().unregisterChangeObserver(obs)
            }
            scopedURL?.stopAccessingSecurityScopedResource()
        }
    }

    private final class PhotosChangeObserverBridge: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
        private let onChange: @Sendable () -> Void
        init(onChange: @escaping @Sendable () -> Void) {
            self.onChange = onChange
            super.init()
        }
        func photoLibraryDidChange(_ changeInstance: PHChange) {
            onChange()
        }
    }
    private let scanner = PhotoLibraryScanner()
    private let stager = PhotoAlbumStager()
    private let thumbnailCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 256 * 1024 * 1024
        cache.countLimit = 1200
        return cache
    }()

    init() {
        let defaults = UserDefaults.standard
        if let rawMode = defaults.string(forKey: PrefKey.sourceMode),
           let mode = ScanSourceMode(rawValue: rawMode)
        {
            self.sourceMode = mode
        }
        if let rawAlgo = defaults.string(forKey: PrefKey.algorithm),
           let algo = PerceptualAlgorithm(rawValue: rawAlgo)
        {
            self.algorithm = algo
        }
        if defaults.object(forKey: PrefKey.similarity) != nil {
            let val = defaults.double(forKey: PrefKey.similarity)
            if (85.0...100.0).contains(val) {
                self.similarity = val
            }
        }
        if defaults.object(forKey: PrefKey.matchRotations) != nil {
            self.matchRotations = defaults.bool(forKey: PrefKey.matchRotations)
        }
        if defaults.object(forKey: PrefKey.protectFavorites) != nil {
            self.protectFavorites = defaults.bool(forKey: PrefKey.protectFavorites)
        }
        if defaults.object(forKey: PrefKey.allowICloudDownloads) != nil {
            self.allowICloudDownloads = defaults.bool(forKey: PrefKey.allowICloudDownloads)
        }
        if let rawTime = defaults.string(forKey: PrefKey.timePreference),
           let pref = TimestampPreference(rawValue: rawTime)
        {
            self.timePreference = pref
        }
        if let rawSort = defaults.string(forKey: PrefKey.sortOrder),
           let order = GroupSortOrder(rawValue: rawSort)
        {
            self.sortOrder = order
        }
    }

    var currentPolicy: KeepPolicy {
        KeepPolicy(protectFavorites: protectFavorites, timePreference: timePreference)
    }

    var needsICloudRescanHint: Bool {
        hasCompletedScan
            && sourceMode == .photosLibrary
            && lastScanAllowedICloud != nil
            && lastScanAllowedICloud != allowICloudDownloads
    }

    func group(withID id: String) -> DuplicateGroup? {
        guard let idx = groupIndexByID[id], idx < groups.count else { return nil }
        return groups[idx]
    }

    var selectedGroup: DuplicateGroup? {
        if let id = selectedGroupID, let hit = group(withID: id) {
            return hit
        }
        return visibleGroups.first ?? groups.first
    }

    func sheetNumber(for group: DuplicateGroup) -> Int {
        (groupIndexByID[group.id] ?? 0) + 1
    }

    func decisionReason(keeper: CandidateAsset, over candidate: CandidateAsset) -> String {
        currentPolicy.decisionReason(keeper: keeper, over: candidate)
    }

    func activeKeeperID(for group: DuplicateGroup) -> String {
        if let preferred = group.assets.first(where: { preferredKeeperAssetIDs.contains($0.id) && !$0.isCorrupt }) {
            return preferred.id
        }
        return group.keeperID
    }

    func isExcluded(_ asset: CandidateAsset) -> Bool {
        excludedAssetIDs.contains(asset.id)
    }

    func isStaged(_ asset: CandidateAsset) -> Bool {
        stagedAssetIDs.contains(asset.id)
    }

    func isGroupFullyStaged(_ group: DuplicateGroup) -> Bool {
        guard sourceMode == .photosLibrary else { return false }
        let unstaged = stageableAssets(for: group)
        let eligibleIgnoringStaged = group.stageableAssets(
            overrideKeeperID: activeKeeperID(for: group),
            excludedAssetIDs: excludedAssetIDs,
            protectFavorites: protectFavorites
        )
        return !eligibleIgnoringStaged.isEmpty && unstaged.isEmpty
    }

    func stageableAssets(for group: DuplicateGroup) -> [CandidateAsset] {
        group.stageableAssets(
            overrideKeeperID: activeKeeperID(for: group),
            excludedAssetIDs: excludedAssetIDs,
            stagedAssetIDs: stagedAssetIDs,
            protectFavorites: protectFavorites
        )
    }

    func reclaimableBytes(for group: DuplicateGroup) -> Int64 {
        group.reclaimableBytes(
            overrideKeeperID: activeKeeperID(for: group),
            excludedAssetIDs: excludedAssetIDs,
            stagedAssetIDs: stagedAssetIDs,
            protectFavorites: protectFavorites
        )
    }

    func setKeeper(_ asset: CandidateAsset, in group: DuplicateGroup) {
        guard !asset.isCorrupt else { return }
        for member in group.assets {
            preferredKeeperAssetIDs.remove(member.id)
        }
        preferredKeeperAssetIDs.insert(asset.id)
        excludedAssetIDs.remove(asset.id)
        selectedAnchorAssetID = asset.id
        recomputeTotals()
    }

    func toggleExclusion(for asset: CandidateAsset) {
        if excludedAssetIDs.contains(asset.id) {
            excludedAssetIDs.remove(asset.id)
        } else {
            excludedAssetIDs.insert(asset.id)
        }
        recomputeTotals()
    }

    // MARK: - Keyboard Triage & Dry-Run Report Export

    func primaryTriageCandidate(in group: DuplicateGroup) -> CandidateAsset? {
        let kID = activeKeeperID(for: group)
        if let stageable = stageableAssets(for: group).first {
            return stageable
        }
        return group.assets.first(where: { $0.id != kID })
    }

    var primaryTriageCandidateForSelectedGroup: CandidateAsset? {
        guard let g = selectedGroup else { return nil }
        return primaryTriageCandidate(in: g)
    }

    func skippablePrimaryCandidate(in group: DuplicateGroup) -> CandidateAsset? {
        let kID = activeKeeperID(for: group)
        return group.assets.first { asset in
            guard asset.id != kID, !asset.isCorrupt else { return false }
            if isStaged(asset) { return false }
            if asset.inProtectedAlbum || (protectFavorites && asset.isFavorite) { return false }
            return true
        }
    }

    var canStageSelectedGroup: Bool {
        guard let g = selectedGroup else { return false }
        return !stageableAssets(for: g).isEmpty
    }

    var canToggleSkipInSelectedGroup: Bool {
        guard let g = selectedGroup else { return false }
        return skippablePrimaryCandidate(in: g) != nil
    }

    func toggleLoupeForSelectedGroup() {
        if loupeCandidate != nil {
            loupeCandidate = nil
            return
        }
        guard let g = selectedGroup, let cand = primaryTriageCandidate(in: g) else { return }
        loupeCandidate = cand
    }

    func triggerStageSelectedGroup() {
        guard let g = selectedGroup,
              !stageableAssets(for: g).isEmpty,
              !isStaging,
              !isScanning
        else { return }
        if sourceMode == .localFolder {
            confirmTrashSelectedGroup = true
        } else {
            Task { await stageGroup(g) }
        }
    }

    func toggleSkipPrimaryCandidateInSelectedGroup() {
        guard let g = selectedGroup,
              let cand = skippablePrimaryCandidate(in: g)
        else { return }
        toggleExclusion(for: cand)
    }

    func selectNextGroup() {
        let list = visibleGroups
        guard !list.isEmpty else { return }
        guard let currentID = selectedGroup?.id,
              let idx = list.firstIndex(where: { $0.id == currentID })
        else {
            selectedGroupID = list.first?.id
            return
        }
        let nextIdx = min(list.count - 1, idx + 1)
        selectedGroupID = list[nextIdx].id
    }

    func selectPreviousGroup() {
        let list = visibleGroups
        guard !list.isEmpty else { return }
        guard let currentID = selectedGroup?.id,
              let idx = list.firstIndex(where: { $0.id == currentID })
        else {
            selectedGroupID = list.first?.id
            return
        }
        let prevIdx = max(0, idx - 1)
        selectedGroupID = list[prevIdx].id
    }

    func buildCurrentExportReport() -> DuplicateExportReport {
        DuplicateReportExporter.buildReport(
            groups: groups,
            source: sourceMode.rawValue,
            algorithm: algorithm,
            similarityThresholdPercent: Int(similarity.rounded()),
            matchRotations: matchRotations,
            protectFavorites: protectFavorites,
            scannedAssetCount: scannedAssetCount,
            preferredKeeperIDs: preferredKeeperAssetIDs,
            excludedAssetIDs: excludedAssetIDs,
            stagedAssetIDs: stagedAssetIDs,
            timePreference: timePreference,
            scanElapsedSeconds: lastScanElapsedSeconds > 0 ? lastScanElapsedSeconds : nil
        )
    }

    func exportReport(format: DuplicateReportFormat) {
        guard !groups.isEmpty, !isExporting else { return }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        switch format {
        case .html:
            panel.allowedContentTypes = [.html]
        case .json:
            panel.allowedContentTypes = [.json]
        case .csv:
            panel.allowedContentTypes = [.commaSeparatedText]
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let stamp = formatter.string(from: Date())
        let prefix = format == .html ? "apple-photos-dedupe-contact-sheet" : "apple-photos-dedupe-report"
        panel.nameFieldStringValue = "\(prefix)-\(stamp).\(format.fileExtension)"
        panel.prompt = "Export"
        let formatLabel = format == .html ? "HTML Contact Sheet" : (format == .json ? "JSON" : "CSV")
        panel.message = "Save a dry-run duplicate report (\(formatLabel)) before staging."

        isModalPanelOpen = true
        let response = panel.runModal()
        isModalPanelOpen = false
        guard response == .OK, let destURL = panel.url else { return }

        let report = buildCurrentExportReport()
        if format == .html {
            let groupsSnapshot = Array(groups.prefix(250))
            let folderURLSnapshot = selectedFolderURL
            let allowNetSnapshot = allowICloudDownloads
            isExporting = true
            Task { [weak self] in
                guard let self else { return }
                defer { self.isExporting = false }
                var uniqueAssets: [CandidateAsset] = []
                var seenIDs = Set<String>()
                for grp in groupsSnapshot {
                    for asset in grp.assets where seenIDs.insert(asset.id).inserted {
                        uniqueAssets.append(asset)
                    }
                }
                let thumbs = await Self.generateExportThumbnails(
                    assets: uniqueAssets,
                    folderURL: folderURLSnapshot,
                    allowNetworkAccess: allowNetSnapshot
                )
                let htmlData = await Task.detached(priority: .userInitiated) {
                    DuplicateReportExporter.encodeHTML(report, thumbnailsByAssetID: thumbs)
                }.value
                do {
                    try htmlData.write(to: destURL, options: .atomic)
                    self.statusBanner = "Exported archival HTML contact sheet (\(self.groups.count) \(self.groups.count == 1 ? "group" : "groups")) to \(destURL.lastPathComponent)."
                } catch {
                    self.errorMessage = "Could not export HTML contact sheet: \(error.localizedDescription)"
                }
            }
            return
        }

        do {
            let data: Data
            switch format {
            case .html:
                data = DuplicateReportExporter.encodeHTML(report)
            case .json:
                data = try DuplicateReportExporter.encodeJSON(report)
            case .csv:
                data = DuplicateReportExporter.encodeCSV(report)
            }
            try data.write(to: destURL, options: .atomic)
            statusBanner = "Exported \(formatLabel) report (\(groups.count) \(groups.count == 1 ? "group" : "groups")) to \(destURL.lastPathComponent)."
        } catch {
            errorMessage = "Could not export report: \(error.localizedDescription)"
        }
    }

    private nonisolated static func generateExportThumbnails(
        assets: [CandidateAsset],
        folderURL: URL?,
        allowNetworkAccess: Bool
    ) async -> [String: Data] {
        var thumbs: [String: Data] = [:]
        thumbs.reserveCapacity(assets.count)
        let batchSize = 8
        var cursor = 0
        while cursor < assets.count {
            let end = min(assets.count, cursor + batchSize)
            let slice = Array(assets[cursor..<end])
            await withTaskGroup(of: (String, Data?).self) { tg in
                for asset in slice {
                    tg.addTask {
                        let img: NSImage?
                        if let fileURL = asset.localFileURL {
                            img = await Self.fetchFileThumbnail(at: fileURL, folderURL: folderURL, maxPixelSize: 360)
                        } else {
                            img = await Self.fetchPhotoKitThumbnail(
                                localIdentifier: asset.id,
                                targetPixelSize: 360,
                                allowNetworkAccess: allowNetworkAccess
                            )
                        }
                        guard let img else { return (asset.id, nil) }
                        return (asset.id, Self.encodeJPEGThumbnail(img, quality: 0.80))
                    }
                }
                for await (id, data) in tg {
                    if let data { thumbs[id] = data }
                }
            }
            cursor = end
        }
        return thumbs
    }

    private nonisolated static func fetchFileThumbnail(at url: URL, folderURL: URL?, maxPixelSize: Int) async -> NSImage? {
        let didAccess = folderURL?.startAccessingSecurityScopedResource() ?? false
        defer {
            if didAccess { folderURL?.stopAccessingSecurityScopedResource() }
        }
        let ext = url.pathExtension.lowercased()
        if ["mov", "mp4", "m4v"].contains(ext) {
            let av = AVURLAsset(url: url)
            let gen = AVAssetImageGenerator(asset: av)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
            let durCM = (try? await av.load(.duration)) ?? .zero
            let durSec = max(0, CMTimeGetSeconds(durCM))
            let sampleTime = durSec.isFinite && durSec > 0.1
                ? CMTime(seconds: min(0.5, durSec * 0.15), preferredTimescale: 600)
                : .zero
            if let (cg, _) = try? await gen.image(at: sampleTime) {
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
            return nil
        }
        let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, srcOpts as CFDictionary) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    private nonisolated static func encodeJPEGThumbnail(_ image: NSImage, quality: CGFloat) -> Data? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        return rep.representation(using: .jpeg, properties: [.compressionFactor: quality])
    }

    /// Generates an amplified optical difference heatmap comparing keeper vs. candidate for the Loupe.
    func differenceImage(keeper: CandidateAsset, candidate: CandidateAsset) async -> NSImage? {
        async let keeperImg = thumbnail(for: keeper, targetPixelSize: 1200)
        async let candImg = thumbnail(for: candidate, targetPixelSize: 1200)
        guard let kNS = await keeperImg,
              let cNS = await candImg,
              let kCG = kNS.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let cCG = cNS.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else {
            return nil
        }
        return await Task.detached(priority: .userInitiated) {
            guard let diffCG = PerceptualHasher.renderDifferenceCGImage(keeper: kCG, candidate: cCG, maxDimension: 1200) else {
                return nil
            }
            return NSImage(cgImage: diffCG, size: NSSize(width: diffCG.width, height: diffCG.height))
        }.value
    }

    /// Computes Laplacian optical focus-sharpness scores for keeper vs. candidate in the Optical Loupe.
    func loupeSharpness(keeper: CandidateAsset, candidate: CandidateAsset) async -> (keeper: Double, candidate: Double)? {
        async let keeperImg = thumbnail(for: keeper, targetPixelSize: 1200)
        async let candImg = thumbnail(for: candidate, targetPixelSize: 1200)
        guard let kNS = await keeperImg,
              let cNS = await candImg,
              let kCG = kNS.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let cCG = cNS.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else {
            return nil
        }
        return await Task.detached(priority: .userInitiated) {
            let kScore = PerceptualHasher.focusSharpnessScore(for: kCG, maxDimension: 512)
            let cScore = PerceptualHasher.focusSharpnessScore(for: cCG, maxDimension: 512)
            return (kScore, cScore)
        }.value
    }

    /// Extracts 3 normalized timeline keyframes (15%, 50%, 85%) for video comparison in the Optical Loupe.
    func videoPreviewFrames(for asset: CandidateAsset) async -> [NSImage] {
        guard asset.mediaKind == .video else { return [] }
        if let fileURL = asset.localFileURL {
            let folderURL = selectedFolderURL
            return await Task.detached(priority: .userInitiated) {
                let didAccess = folderURL?.startAccessingSecurityScopedResource() ?? false
                defer { if didAccess { folderURL?.stopAccessingSecurityScopedResource() } }
                let av = AVURLAsset(url: fileURL)
                let cgs = await VideoKeyframeHasher.extractPreviewFrames(for: av, maxDimension: 360)
                return cgs.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            }.value
        }
        let allowNet = allowICloudDownloads
        let localID = asset.id
        return await Task.detached(priority: .userInitiated) {
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localID], options: nil)
            guard let phAsset = fetched.firstObject else { return [] }
            let opts = PHVideoRequestOptions()
            opts.deliveryMode = .mediumQualityFormat
            opts.isNetworkAccessAllowed = allowNet
            final class Box: @unchecked Sendable { var asset: AVAsset? }
            let avAsset: AVAsset? = await withCheckedContinuation { cont in
                let box = Box()
                PHImageManager.default().requestAVAsset(forVideo: phAsset, options: opts) { av, _, _ in
                    box.asset = av
                    cont.resume(returning: box.asset)
                }
            }
            guard let avAsset else { return [] }
            let cgs = await VideoKeyframeHasher.extractPreviewFrames(for: avAsset, maxDimension: 360)
            return cgs.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
        }.value
    }

    func handleDroppedFolderURL(_ url: URL) {
        guard !isScanning else { return }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            statusBanner = "Drop a folder onto the window to scan local files for duplicates."
            return
        }
        sourceMode = .localFolder
        updateSelectedFolderURL(url)
        resetResults()
        startScan()
    }

    private func updateSelectedFolderURL(_ url: URL?) {
        selectedFolderURL = url
        cleanupBox.setScopedURL(url)
    }

    /// Loads an AVPlayerItem for inline side-by-side video playback inside the Optical Loupe.
    func videoPlayerItem(for asset: CandidateAsset) async -> AVPlayerItem? {
        guard asset.mediaKind == .video else { return nil }
        if let fileURL = asset.localFileURL {
            return AVPlayerItem(url: fileURL)
        }
        let allowNet = allowICloudDownloads
        let localID = asset.id
        final class ItemBox: @unchecked Sendable { var item: AVPlayerItem? }
        return await withCheckedContinuation { cont in
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localID], options: nil)
            guard let phAsset = fetched.firstObject else {
                cont.resume(returning: nil)
                return
            }
            let opts = PHVideoRequestOptions()
            opts.deliveryMode = .mediumQualityFormat
            opts.isNetworkAccessAllowed = allowNet
            let box = ItemBox()
            PHImageManager.default().requestPlayerItem(forVideo: phAsset, options: opts) { playerItem, _ in
                box.item = playerItem
                cont.resume(returning: box.item)
            }
        }
    }

    func prepareClearCachePrompt() async {
        let stats = await scanner.cacheStats()
        if stats.rowCount > 0 {
            let sizeText = ByteCountFormatter.string(fromByteCount: stats.diskBytes, countStyle: .file)
            cacheStatsSummary = "Removes \(stats.rowCount.formatted()) cached hashes (\(sizeText) on disk). Photos and albums stay untouched; your next scan will re-index fresh signatures."
        } else {
            cacheStatsSummary = "The local hash cache is currently empty. Photos and albums stay untouched."
        }
        confirmClearCache = true
    }

    func copyDiagnosticsToPasteboard() {
        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
        let build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "0"
        let osVer = ProcessInfo.processInfo.operatingSystemVersionString
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let arch: String
        #if arch(arm64)
        arch = "arm64"
        #else
        arch = "x86_64"
        #endif
        let lines = [
            "apple-photos-dedupe diagnostics (zero personal filenames or paths)",
            "App: \(version) (\(build)) · Arch: \(arch) · CPUs: \(cores)",
            "macOS: \(osVer)",
            "Source: \(sourceMode.rawValue) · Limited Photos Access: \(isLimitedPhotosAccess)",
            "Engine: \(algorithm.rawValue) · Similarity: \(Int(similarity.rounded()))% · Rotations: \(matchRotations)",
            "Rules: ProtectFavorites=\(protectFavorites) · iCloudDownloads=\(allowICloudDownloads) · TieBreaker=\(timePreference.rawValue)",
            "Last Scan: \(scannedAssetCount) scanned · \(cacheHitCount) cache hits · \(skippedICloudCount) iCloud skipped · \(groups.count) sheets · \(String(format: "%.2fs", lastScanElapsedSeconds))",
        ]
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        statusBanner = "Copied anonymous diagnostic summary to clipboard."
    }

    func revealInFinder(_ asset: CandidateAsset) {
        guard let url = asset.localFileURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Select Folder"
        panel.message = "Choose a folder of photos or videos to scan for duplicates."
        isModalPanelOpen = true
        let response = panel.runModal()
        isModalPanelOpen = false
        if response == .OK, let url = panel.url {
            updateSelectedFolderURL(url)
            resetResults()
        }
    }

    func loadUserAlbumsIfAuthorized() async {
        let status = await stager.authorizationStatus()
        isLimitedPhotosAccess = (status == .limited)
        if status == .authorized || status == .limited {
            registerPhotosObserverIfNeeded()
            availableAlbums = await stager.fetchUserAlbums()
        }
    }

    private func registerPhotosObserverIfNeeded() {
        guard !cleanupBox.hasObserver() else { return }
        let bridge = PhotosChangeObserverBridge { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleExternalPhotosSync()
            }
        }
        cleanupBox.setObserver(bridge)
        PHPhotoLibrary.shared().register(bridge)
    }

    private func scheduleExternalPhotosSync() {
        guard sourceMode == .photosLibrary, !isScanning, !groups.isEmpty else { return }
        externalSyncTask?.cancel()
        let trackedIDs = Array(Set(groups.flatMap { $0.assets.map(\.id) }))
        guard !trackedIDs.isEmpty else { return }

        externalSyncTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled, !self.isScanning, self.sourceMode == .photosLibrary else { return }
            let existingIDs: Set<String> = await Task.detached(priority: .utility) {
                var alive = Set<String>()
                alive.reserveCapacity(trackedIDs.count)
                autoreleasepool {
                    let fetched = PHAsset.fetchAssets(withLocalIdentifiers: trackedIDs, options: nil)
                    fetched.enumerateObjects { asset, _, _ in
                        alive.insert(asset.localIdentifier)
                    }
                }
                return alive
            }.value
            guard !Task.isCancelled else { return }
            let deletedIDs = Set(trackedIDs).subtracting(existingIDs)
            guard !deletedIDs.isEmpty else { return }

            var remaining = self.cachedRecords
            remaining.removeAll { deletedIDs.contains($0.asset.id) }
            self.setCachedRecords(remaining)
            self.stagedAssetIDs.subtract(deletedIDs)
            self.lastStagedAssetIDs.removeAll { deletedIDs.contains($0) }
            self.preferredKeeperAssetIDs.subtract(deletedIDs)
            self.excludedAssetIDs.subtract(deletedIDs)
            self.enrichmentAttemptedIDs.subtract(deletedIDs)
            self.scheduleRecluster(debounced: false)
            self.statusBanner = "Synced with Apple Photos: removed \(deletedIDs.count) deleted \(deletedIDs.count == 1 ? "item" : "items") from contact sheets."
        }
    }

    func startScan() {
        guard !isScanning else { return }
        if sourceMode == .localFolder && selectedFolderURL == nil {
            chooseFolder()
            guard selectedFolderURL != nil else { return }
        }

        reclusterTask?.cancel()
        backgroundEnrichTask?.cancel()
        metadataHydrateTask?.cancel()
        externalSyncTask?.cancel()
        isBackgroundEnriching = false
        isScanning = true
        scanStartUptime = ProcessInfo.processInfo.systemUptime
        enrichmentAttemptedIDs.removeAll()
        errorMessage = nil
        statusBanner = nil
        photosAccessDenied = false
        stagedAssetIDs.removeAll()
        lastStagedAssetIDs.removeAll()
        progress = ScanProgress(phase: "Preparing scan…", completed: 0, total: 0)

        let mode = sourceMode
        let folderURL = selectedFolderURL
        let algo = algorithm
        let minSim = Int(similarity.rounded())
        let rot = matchRotations
        let allowNet = allowICloudDownloads
        let albumIDs = protectedAlbumIDs
        let policy = currentPolicy
        let scannerRef = scanner
        let stagerRef = stager

        let progressHandler: @Sendable (ScanProgress) -> Void = { [weak self] prog in
            Task { @MainActor in
                self?.progress = prog
            }
        }

        scanTask = Task { [weak self] in
            do {
                let session: ScanSession
                var fetchedAlbums: [UserAlbumInfo]?
                var fetchedLockedIDs: Set<String> = []
                switch mode {
                case .photosLibrary:
                    session = try await scannerRef.scanPhotosLibrary(
                        algorithm: algo,
                        minSimilarityPercent: minSim,
                        matchRotations: rot,
                        allowICloudDownloads: allowNet,
                        protectedAlbumIDs: albumIDs,
                        policy: policy,
                        onProgress: progressHandler
                    )
                    fetchedAlbums = await stagerRef.fetchUserAlbums()
                    fetchedLockedIDs = await stagerRef.assetIDs(inAlbumsWithIDs: albumIDs)
                case .localFolder:
                    guard let folderURL else {
                        self?.isScanning = false
                        return
                    }
                    session = try await scannerRef.scanLocalFolder(
                        at: folderURL,
                        algorithm: algo,
                        minSimilarityPercent: minSim,
                        matchRotations: rot,
                        policy: policy,
                        onProgress: progressHandler
                    )
                }

                guard let self, !Task.isCancelled else {
                    self?.isScanning = false
                    self?.progress = nil
                    return
                }

                if let fetchedAlbums {
                    self.availableAlbums = fetchedAlbums
                }
                if mode == .photosLibrary {
                    self.isLimitedPhotosAccess = (await stagerRef.authorizationStatus() == .limited)
                    self.registerPhotosObserverIfNeeded()
                } else {
                    self.isLimitedPhotosAccess = false
                }
                self.protectedAlbumAssetIDs = fetchedLockedIDs
                self.lastScanAllowedICloud = (mode == .photosLibrary) ? allowNet : nil
                self.setCachedRecords(session.records)
                let ordered = self.sortGroups(session.groups)
                self.setGroups(ordered)
                self.recomputeTotals()
                self.scannedAssetCount = session.scannedCount
                self.cacheHitCount = session.cacheHitCount
                self.skippedICloudCount = session.skippedICloudCount
                self.lastScanElapsedSeconds = session.elapsedSeconds
                self.filterMode = .all
                self.hasCompletedScan = true
                self.selectedGroupID = ordered.first?.id
                self.isScanning = false
                self.progress = nil
                if !ordered.isEmpty {
                    let secs = String(format: "%.2fs", session.elapsedSeconds)
                    self.statusBanner = "Scanned \(session.scannedCount.formatted()) items in \(secs) · found \(ordered.count.formatted()) duplicate \(ordered.count == 1 ? "sheet" : "sheets")."
                    if mode == .photosLibrary {
                        self.startBackgroundGroupEnrichment()
                    }
                }
            } catch is CancellationError {
                self?.isScanning = false
                self?.progress = nil
            } catch let err as PhotoStagerError where err == .unauthorized {
                self?.isScanning = false
                self?.progress = nil
                self?.photosAccessDenied = true
                self?.errorMessage = err.localizedDescription
            } catch {
                self?.isScanning = false
                self?.progress = nil
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    func cancelScan() {
        scanTask?.cancel()
        scanTask = nil
        reclusterTask?.cancel()
        reclusterTask = nil
        enrichGroupTask?.cancel()
        enrichGroupTask = nil
        backgroundEnrichTask?.cancel()
        backgroundEnrichTask = nil
        metadataHydrateTask?.cancel()
        metadataHydrateTask = nil
        isBackgroundEnriching = false
        isScanning = false
        progress = nil
    }

    func stageAllCandidates() async {
        let targets = groups.flatMap { stageableAssets(for: $0) }
        await stage(assets: targets)
    }

    func stageGroup(_ group: DuplicateGroup) async {
        let targets = stageableAssets(for: group)
        await stage(assets: targets)
    }

    private func stage(assets: [CandidateAsset]) async {
        guard !assets.isEmpty, !isStaging else { return }
        isStaging = true
        errorMessage = nil
        statusBanner = nil

        defer { isStaging = false }

        switch sourceMode {
        case .photosLibrary:
            do {
                let ids = assets.map(\.id)
                let added = try await stager.stageCandidates(assetIdentifiers: ids)
                stagedAssetIDs.formUnion(ids)
                recomputeTotals()
                if added > 0 {
                    lastStagedAssetIDs = ids
                    statusBanner = "Staged \(added) \(added == 1 ? "item" : "items") to \"\(PhotoAlbumStager.defaultAlbumTitle)\" (originals untouched). In Apple Photos, select all in that album and press ⌘⌫ to delete."
                } else {
                    lastStagedAssetIDs.removeAll()
                    statusBanner = "Selected items are already in \"\(PhotoAlbumStager.defaultAlbumTitle)\"."
                }
                ensureSelectionVisible()
            } catch {
                errorMessage = error.localizedDescription
            }
        case .localFolder:
            guard let folderURL = selectedFolderURL else { return }
            let targetAssets = assets
            let outcome: (trashedIDs: Set<String>, lastError: String?) = await Task.detached(priority: .userInitiated) {
                let didAccess = folderURL.startAccessingSecurityScopedResource()
                defer { if didAccess { folderURL.stopAccessingSecurityScopedResource() } }

                let rootRealPath = folderURL.resolvingSymlinksInPath().standardizedFileURL.path
                let rootPrefix = rootRealPath.hasSuffix("/") ? rootRealPath : (rootRealPath + "/")

                var trashedIDs = Set<String>()
                var lastErr: String?
                for asset in targetAssets {
                    guard let url = asset.localFileURL else { continue }
                    let vals = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                    guard vals?.isSymbolicLink != true, vals?.isRegularFile == true else { continue }
                    let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
                    guard resolved.hasPrefix(rootPrefix) else { continue }

                    do {
                        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                        trashedIDs.insert(asset.id)
                    } catch {
                        lastErr = "Could not move \(asset.filename) to Trash (external or network volumes may not support Trash): \(error.localizedDescription)"
                    }
                }
                return (trashedIDs, lastErr)
            }.value

            if let err = outcome.lastError {
                errorMessage = err
            }
            if !outcome.trashedIDs.isEmpty {
                let trashedIDs = outcome.trashedIDs
                lastStagedAssetIDs.removeAll()
                var remaining = cachedRecords
                remaining.removeAll { trashedIDs.contains($0.asset.id) }
                setCachedRecords(remaining)
                preferredKeeperAssetIDs.subtract(trashedIDs)
                excludedAssetIDs.subtract(trashedIDs)
                scheduleRecluster(debounced: false)
                statusBanner = "Moved \(trashedIDs.count) duplicate \(trashedIDs.count == 1 ? "file" : "files") to Trash."
            }
        }
    }

    func undoLastStage() async {
        guard sourceMode == .photosLibrary, !lastStagedAssetIDs.isEmpty, !isStaging else { return }
        let idsToRemove = lastStagedAssetIDs
        isStaging = true
        errorMessage = nil
        defer { isStaging = false }
        do {
            let removed = try await stager.unstageCandidates(assetIdentifiers: idsToRemove)
            stagedAssetIDs.subtract(idsToRemove)
            lastStagedAssetIDs.removeAll()
            recomputeTotals()
            ensureSelectionVisible()
            statusBanner = "Removed \(removed) \(removed == 1 ? "item" : "items") from \"\(PhotoAlbumStager.defaultAlbumTitle)\"."
        } catch {
            errorMessage = "Could not undo staging: \(error.localizedDescription)"
        }
    }

    func clearLocalHashCache() async {
        guard !isScanning else { return }
        do {
            try await scanner.clearCache()
            cacheHitCount = 0
            statusBanner = "Cleared local SQLite hash cache. Your next scan will re-index fresh signatures."
        } catch {
            errorMessage = "Could not clear local hash cache: \(error.localizedDescription)"
        }
    }

    func openPhotosApp() {
        let photosURL = URL(fileURLWithPath: "/System/Applications/Photos.app")
        NSWorkspace.shared.openApplication(at: photosURL, configuration: NSWorkspace.OpenConfiguration())
    }

    func openPhotosPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Thumbnail Loading

    func thumbnail(for asset: CandidateAsset, targetPixelSize: Int = 360) async -> NSImage? {
        let cacheKey = "\(asset.id):\(targetPixelSize)" as NSString
        if let cached = thumbnailCache.object(forKey: cacheKey) {
            return cached
        }

        let loaded: NSImage?
        if let fileURL = asset.localFileURL {
            loaded = await loadFileThumbnail(at: fileURL, maxPixelSize: targetPixelSize)
        } else {
            loaded = await loadPhotoKitThumbnail(localIdentifier: asset.id, targetPixelSize: targetPixelSize)
        }

        if let loaded {
            let rep = loaded.representations.first
            let pxW = (rep?.pixelsWide ?? 0) > 0 ? rep!.pixelsWide : Int(loaded.size.width)
            let pxH = (rep?.pixelsHigh ?? 0) > 0 ? rep!.pixelsHigh : Int(loaded.size.height)
            let cost = max(1024, pxW * pxH * 4)
            thumbnailCache.setObject(loaded, forKey: cacheKey, cost: cost)
        }
        return loaded
    }

    private func loadFileThumbnail(at url: URL, maxPixelSize: Int) async -> NSImage? {
        let folderURL = selectedFolderURL
        return await Task.detached(priority: .utility) {
            let didAccess = folderURL?.startAccessingSecurityScopedResource() ?? false
            defer {
                if didAccess { folderURL?.stopAccessingSecurityScopedResource() }
            }
            let ext = url.pathExtension.lowercased()
            if ["mov", "mp4", "m4v"].contains(ext) {
                let av = AVURLAsset(url: url)
                let gen = AVAssetImageGenerator(asset: av)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
                let durCM = (try? await av.load(.duration)) ?? .zero
                let durSec = max(0, CMTimeGetSeconds(durCM))
                let sampleTime = durSec.isFinite && durSec > 0.1
                    ? CMTime(seconds: min(0.5, durSec * 0.15), preferredTimescale: 600)
                    : .zero
                if let (cg, _) = try? await gen.image(at: sampleTime) {
                    return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                }
                return nil
            }
            let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let src = CGImageSourceCreateWithURL(url as CFURL, srcOpts as CFDictionary) else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }.value
    }

    private final class ThumbnailRequestGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<NSImage?, Never>?
        private var requestID: PHImageRequestID = PHInvalidImageRequestID
        private var fallbackImage: NSImage?
        private var cancelled = false

        func attach(_ cont: CheckedContinuation<NSImage?, Never>) {
            lock.lock()
            let alreadyCancelled = cancelled
            if !alreadyCancelled {
                continuation = cont
            }
            lock.unlock()
            if alreadyCancelled {
                cont.resume(returning: nil)
            }
        }

        func setRequestID(_ id: PHImageRequestID) {
            var shouldCancel = false
            lock.lock()
            requestID = id
            shouldCancel = cancelled && id != PHInvalidImageRequestID
            lock.unlock()
            if shouldCancel {
                PHImageManager.default().cancelImageRequest(id)
            }
        }

        func storeFallback(_ image: NSImage?) {
            guard let image else { return }
            lock.lock()
            if continuation != nil {
                fallbackImage = image
            }
            lock.unlock()
        }

        func finish(_ image: NSImage?) {
            var cont: CheckedContinuation<NSImage?, Never>?
            lock.lock()
            cont = continuation
            continuation = nil
            fallbackImage = nil
            lock.unlock()
            cont?.resume(returning: image)
        }

        func cancelOrTimeout(useFallback: Bool) {
            var cont: CheckedContinuation<NSImage?, Never>?
            var reqID: PHImageRequestID = PHInvalidImageRequestID
            var fb: NSImage?
            lock.lock()
            if !useFallback {
                cancelled = true
            }
            cont = continuation
            continuation = nil
            reqID = requestID
            fb = useFallback ? fallbackImage : nil
            fallbackImage = nil
            lock.unlock()
            if reqID != PHInvalidImageRequestID {
                PHImageManager.default().cancelImageRequest(reqID)
            }
            cont?.resume(returning: fb)
        }
    }

    private func loadPhotoKitThumbnail(localIdentifier: String, targetPixelSize: Int) async -> NSImage? {
        let allowNet = allowICloudDownloads
        return await Self.fetchPhotoKitThumbnail(
            localIdentifier: localIdentifier,
            targetPixelSize: targetPixelSize,
            allowNetworkAccess: allowNet
        )
    }

    private nonisolated static func fetchPhotoKitThumbnail(
        localIdentifier: String,
        targetPixelSize: Int,
        allowNetworkAccess: Bool
    ) async -> NSImage? {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let phAsset = fetched.firstObject else { return nil }

        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .fast
        opts.isNetworkAccessAllowed = allowNetworkAccess

        let gate = ThumbnailRequestGate()
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(allowNetworkAccess ? 45 : 12))
            gate.cancelOrTimeout(useFallback: true)
        }
        defer { watchdog.cancel() }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.attach(continuation)
                let reqID = PHImageManager.default().requestImage(
                    for: phAsset,
                    targetSize: CGSize(width: targetPixelSize, height: targetPixelSize),
                    contentMode: .aspectFit,
                    options: opts
                ) { image, info in
                    let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                    let cancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
                    let hasError = info?[PHImageErrorKey] != nil
                    let inCloud = (info?[PHImageResultIsInCloudKey] as? Bool) ?? false

                    if cancelled {
                        gate.finish(nil)
                        return
                    }
                    if !degraded || (inCloud && !allowNetworkAccess) || hasError || image == nil {
                        gate.finish(image)
                    } else {
                        gate.storeFallback(image)
                    }
                }
                gate.setRequestID(reqID)
            }
        } onCancel: {
            gate.cancelOrTimeout(useFallback: false)
        }
    }

    // MARK: - Off-Main-Actor Re-clustering & On-Demand Vision Backfill

    private func resetResults() {
        reclusterTask?.cancel()
        enrichGroupTask?.cancel()
        backgroundEnrichTask?.cancel()
        metadataHydrateTask?.cancel()
        externalSyncTask?.cancel()
        isBackgroundEnriching = false
        enrichmentAttemptedIDs.removeAll()
        confirmVisionBackfill = false
        pendingVisionBackfillCount = 0
        setCachedRecords([])
        setGroups([])
        totalStageableCount = 0
        totalReclaimableBytes = 0
        preferredKeeperAssetIDs = []
        excludedAssetIDs = []
        stagedAssetIDs = []
        lastStagedAssetIDs = []
        selectedGroupID = nil
        selectedAnchorAssetID = nil
        loupeCandidate = nil
        confirmTrashSelectedGroup = false
        skippedICloudCount = 0
        lastScanElapsedSeconds = 0
        filterMode = .all
        searchQuery = ""
        lastScanAllowedICloud = nil
        hasCompletedScan = false
        statusBanner = nil
        errorMessage = nil
        thumbnailCache.removeAllObjects()
    }

    private func handleAlgorithmChange() {
        guard !cachedRecords.isEmpty, !isScanning else { return }
        if algorithm == .visionFeaturePrint {
            let missingCount = cachedRecords.reduce(0) { acc, rec in
                let missing = rec.asset.mediaKind != .video
                    && !rec.signature.isCorrupt
                    && !rec.signature.isSkippedICloud
                    && rec.signature.visionPrints.isEmpty
                return acc + (missing ? 1 : 0)
            }
            if missingCount > 1_000 {
                pendingVisionBackfillCount = missingCount
                confirmVisionBackfill = true
                return
            }
            if missingCount > 0 {
                runVisionBackfill()
                return
            }
        }
        scheduleRecluster(debounced: false)
    }

    func confirmStartVisionBackfill() {
        confirmVisionBackfill = false
        pendingVisionBackfillCount = 0
        runVisionBackfill()
    }

    func cancelVisionBackfill() {
        confirmVisionBackfill = false
        pendingVisionBackfillCount = 0
        algorithm = lastNonVisionAlgorithm
    }

    private func runVisionBackfill() {
        reclusterTask?.cancel()
        isScanning = true
        scanStartUptime = ProcessInfo.processInfo.systemUptime
        errorMessage = nil
        let recordsSnapshot = cachedRecords
        let folderURL = sourceMode == .localFolder ? selectedFolderURL : nil
        let allowNet = allowICloudDownloads
        let scannerRef = scanner

        let progressHandler: @Sendable (ScanProgress) -> Void = { [weak self] prog in
            Task { @MainActor in
                self?.progress = prog
            }
        }

        scanTask = Task { [weak self] in
            do {
                let enriched = try await scannerRef.backfillVisionSignatures(
                    for: recordsSnapshot,
                    folderURL: folderURL,
                    allowICloudDownloads: allowNet,
                    onProgress: progressHandler
                )
                guard let self, !Task.isCancelled else {
                    self?.isScanning = false
                    self?.progress = nil
                    return
                }
                self.setCachedRecords(enriched)
                self.isScanning = false
                self.progress = nil
                self.scheduleRecluster(debounced: false)
            } catch is CancellationError {
                self?.isScanning = false
                self?.progress = nil
            } catch {
                self?.isScanning = false
                self?.progress = nil
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    private func refreshProtectedAlbumsAndRecluster() async {
        guard sourceMode == .photosLibrary else { return }
        protectedAlbumAssetIDs = await stager.assetIDs(inAlbumsWithIDs: protectedAlbumIDs)
        scheduleRecluster(debounced: false)
    }

    private final class ReclusterCancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        var isCancelled: Bool {
            lock.lock()
            let val = cancelled
            lock.unlock()
            return val
        }
    }

    private func scheduleRecluster(debounced: Bool) {
        guard !cachedRecords.isEmpty else {
            setGroups([])
            selectedGroupID = nil
            return
        }

        reclusterTask?.cancel()
        let recordsSnapshot = cachedRecords
        let algo = algorithm
        let minSim = Int(similarity.rounded())
        let rot = matchRotations
        let policy = currentPolicy
        let lockedIDs: Set<String>? = (sourceMode == .photosLibrary) ? protectedAlbumAssetIDs : nil

        reclusterTask = Task { [weak self] in
            if debounced {
                try? await Task.sleep(for: .milliseconds(35))
            }
            guard !Task.isCancelled else { return }

            let cancelFlag = ReclusterCancelFlag()
            let computed = await withTaskCancellationHandler {
                await Task.detached(priority: .userInitiated) {
                    PhotoLibraryScanner.recluster(
                        records: recordsSnapshot,
                        algorithm: algo,
                        minSimilarityPercent: minSim,
                        matchRotations: rot,
                        policy: policy,
                        protectedAlbumAssetIDs: lockedIDs,
                        isCancelled: { cancelFlag.isCancelled }
                    )
                }.value
            } onCancel: {
                cancelFlag.cancel()
            }

            guard let self, !Task.isCancelled else { return }
            let sorted = self.sortGroups(computed)
            let previousID = self.selectedGroupID
            let anchorAsset = self.selectedAnchorAssetID

            self.setGroups(sorted)
            self.recomputeTotals()
            if let previousID, self.groupIndexByID[previousID] != nil {
                self.selectedGroupID = previousID
            } else if let anchorAsset,
                      let matching = sorted.first(where: { grp in grp.assets.contains(where: { $0.id == anchorAsset }) })
            {
                self.selectedGroupID = matching.id
            } else {
                self.selectedGroupID = sorted.first?.id
            }
            if self.sourceMode == .photosLibrary {
                self.hydrateAnyPlaceholderFilenamesInGroups()
            }
        }
    }

    /// Hydrates real PHAssetResource filenames/UTIs whenever dragging the similarity slider exposes newly clustered
    /// Apple Photos assets that still carry placeholder names from deferred XPC scanning.
    private func hydrateAnyPlaceholderFilenamesInGroups() {
        var placeholderIDs = Set<String>()
        for grp in groups {
            for asset in grp.assets where asset.localFileURL == nil && asset.filename.hasPrefix("Asset-") {
                placeholderIDs.insert(asset.id)
            }
        }
        guard !placeholderIDs.isEmpty else { return }

        metadataHydrateTask?.cancel()
        let recordsSnapshot = cachedRecords
        let scannerRef = scanner
        metadataHydrateTask = Task { [weak self] in
            let hydrated = await scannerRef.hydratePhotoKitMetadata(
                for: recordsSnapshot,
                targetAssetIDs: placeholderIDs
            )
            guard let self, !Task.isCancelled, !hydrated.isEmpty else { return }

            for (assetID, info) in hydrated {
                guard let idx = self.recordIndexByID[assetID], idx < self.cachedRecords.count else { continue }
                let rec = self.cachedRecords[idx]
                let updated = CandidateAsset(
                    id: rec.asset.id,
                    filename: info.filename,
                    pixelWidth: rec.asset.pixelWidth,
                    pixelHeight: rec.asset.pixelHeight,
                    byteSize: rec.asset.byteSize,
                    duration: rec.asset.duration,
                    creationDate: rec.asset.creationDate,
                    modificationDate: rec.asset.modificationDate,
                    formatFidelity: MediaFormatFidelity.infer(filename: info.filename, utiIdentifier: info.uti),
                    mediaKind: info.mediaKind,
                    isFavorite: rec.asset.isFavorite,
                    inProtectedAlbum: rec.asset.inProtectedAlbum,
                    hasLocation: rec.asset.hasLocation,
                    isCorrupt: rec.asset.isCorrupt
                )
                self.cachedRecords[idx] = ScannedItemRecord(asset: updated, exactSHA256: rec.exactSHA256, signature: rec.signature)
            }

            var updatedGroups = self.groups
            for gIdx in updatedGroups.indices {
                let grp = updatedGroups[gIdx]
                guard grp.assets.contains(where: { hydrated[$0.id] != nil }) else { continue }
                let newAssets = grp.assets.map { a -> CandidateAsset in
                    guard let info = hydrated[a.id] else { return a }
                    return CandidateAsset(
                        id: a.id,
                        filename: info.filename,
                        pixelWidth: a.pixelWidth,
                        pixelHeight: a.pixelHeight,
                        byteSize: a.byteSize,
                        duration: a.duration,
                        creationDate: a.creationDate,
                        modificationDate: a.modificationDate,
                        formatFidelity: MediaFormatFidelity.infer(filename: info.filename, utiIdentifier: info.uti),
                        mediaKind: info.mediaKind,
                        isFavorite: a.isFavorite,
                        inProtectedAlbum: a.inProtectedAlbum,
                        hasLocation: a.hasLocation,
                        isCorrupt: a.isCorrupt
                    )
                }
                let decision = self.currentPolicy.selectDuplicatesToStage(in: newAssets)
                let newKeeper = decision.keeperID ?? grp.keeperID
                let ordered = newAssets.sorted { lhs, rhs in
                    if lhs.id == newKeeper { return true }
                    if rhs.id == newKeeper { return false }
                    if lhs.formatFidelity != rhs.formatFidelity { return lhs.formatFidelity > rhs.formatFidelity }
                    return lhs.pixelCount > rhs.pixelCount
                }
                updatedGroups[gIdx] = DuplicateGroup(
                    id: grp.id,
                    matchTier: grp.matchTier,
                    similarityPercent: grp.similarityPercent,
                    assets: ordered,
                    keeperID: newKeeper,
                    stageIDs: decision.keeperID != nil ? decision.stageIDs : grp.stageIDs
                )
            }
            self.setGroups(updatedGroups)
            self.recomputeTotals()
        }
    }

    /// Progressively populates exact byte sizes & SHA-256 verification across matched Apple Photos image groups
    /// without blocking scan completion or touching iCloud originals when iCloud downloads are off.
    private func startBackgroundGroupEnrichment() {
        backgroundEnrichTask?.cancel()
        let imageGroups = groups.filter { grp in
            grp.matchTier != .videoKeyframes && grp.assets.contains { $0.localFileURL == nil && $0.byteSize == 0 }
        }
        let targets = Array(imageGroups.prefix(200))
        guard !targets.isEmpty else { return }

        let allowNet = allowICloudDownloads
        let scannerRef = scanner
        isBackgroundEnriching = true

        backgroundEnrichTask = Task { [weak self] in
            defer { self?.isBackgroundEnriching = false }
            let batchSize = 4
            var cursor = 0
            while cursor < targets.count {
                guard let self, !Task.isCancelled else { return }
                let end = min(targets.count, cursor + batchSize)
                let slice = targets[cursor..<end]
                var batchRecords: [ScannedItemRecord] = []
                for grp in slice {
                    for asset in grp.assets {
                        guard asset.localFileURL == nil,
                              let idx = self.recordIndexByID[asset.id],
                              idx < self.cachedRecords.count
                        else { continue }
                        let rec = self.cachedRecords[idx]
                        if rec.asset.byteSize == 0 || rec.exactSHA256 == nil {
                            batchRecords.append(rec)
                        }
                    }
                }
                if !batchRecords.isEmpty {
                    let enriched = await scannerRef.enrichPhotoKitGroupResources(
                        records: batchRecords,
                        allowICloudDownloads: allowNet
                    )
                    guard !Task.isCancelled else { return }
                    if !enriched.isEmpty {
                        self.applyEnrichedResources(enriched, targetGroupIDs: Set(slice.map(\.id)))
                    }
                }
                cursor = end
            }
        }
    }

    private func applyEnrichedResources(
        _ enriched: [String: (byteSize: Int64, sha256: String?)],
        targetGroupIDs: Set<String>
    ) {
        for (assetID, info) in enriched {
            guard let idx = recordIndexByID[assetID], idx < cachedRecords.count else { continue }
            let rec = cachedRecords[idx]
            let newBytes = info.byteSize > 0 ? info.byteSize : rec.asset.byteSize
            let newSHA = info.sha256 ?? rec.exactSHA256
            let updatedAsset = CandidateAsset(
                id: rec.asset.id,
                filename: rec.asset.filename,
                pixelWidth: rec.asset.pixelWidth,
                pixelHeight: rec.asset.pixelHeight,
                byteSize: newBytes,
                duration: rec.asset.duration,
                creationDate: rec.asset.creationDate,
                modificationDate: rec.asset.modificationDate,
                formatFidelity: rec.asset.formatFidelity,
                mediaKind: rec.asset.mediaKind,
                isFavorite: rec.asset.isFavorite,
                inProtectedAlbum: rec.asset.inProtectedAlbum,
                hasLocation: rec.asset.hasLocation,
                isCorrupt: rec.asset.isCorrupt
            )
            cachedRecords[idx] = ScannedItemRecord(asset: updatedAsset, exactSHA256: newSHA, signature: rec.signature)
        }

        var didChangeGroup = false
        for targetGroupID in targetGroupIDs {
            guard let gIdx = groupIndexByID[targetGroupID], gIdx < groups.count else { continue }
            let oldGroup = groups[gIdx]
            let rawUpdatedAssets = oldGroup.assets.map { a -> CandidateAsset in
                guard let info = enriched[a.id], info.byteSize > 0 else { return a }
                return CandidateAsset(
                    id: a.id,
                    filename: a.filename,
                    pixelWidth: a.pixelWidth,
                    pixelHeight: a.pixelHeight,
                    byteSize: info.byteSize,
                    duration: a.duration,
                    creationDate: a.creationDate,
                    modificationDate: a.modificationDate,
                    formatFidelity: a.formatFidelity,
                    mediaKind: a.mediaKind,
                    isFavorite: a.isFavorite,
                    inProtectedAlbum: a.inProtectedAlbum,
                    hasLocation: a.hasLocation,
                    isCorrupt: a.isCorrupt
                )
            }

            let decision = currentPolicy.selectDuplicatesToStage(in: rawUpdatedAssets)
            let newKeeperID = decision.keeperID ?? oldGroup.keeperID
            let orderedUpdatedAssets = rawUpdatedAssets.sorted { lhs, rhs in
                if lhs.id == newKeeperID { return true }
                if rhs.id == newKeeperID { return false }
                if lhs.formatFidelity != rhs.formatFidelity { return lhs.formatFidelity > rhs.formatFidelity }
                if lhs.pixelCount != rhs.pixelCount { return lhs.pixelCount > rhs.pixelCount }
                return lhs.byteSize > rhs.byteSize
            }

            let shas = Set(orderedUpdatedAssets.compactMap { a -> String? in
                guard let idx = recordIndexByID[a.id], idx < cachedRecords.count else { return nil }
                return cachedRecords[idx].exactSHA256
            })
            let allHaveSHA = orderedUpdatedAssets.allSatisfy { a in
                guard let idx = recordIndexByID[a.id], idx < cachedRecords.count else { return false }
                return cachedRecords[idx].exactSHA256 != nil
            }
            let isExact = allHaveSHA && shas.count == 1
            groups[gIdx] = DuplicateGroup(
                id: oldGroup.id,
                matchTier: isExact ? .exactSHA256 : oldGroup.matchTier,
                similarityPercent: isExact ? 100 : oldGroup.similarityPercent,
                assets: orderedUpdatedAssets,
                keeperID: newKeeperID,
                stageIDs: decision.keeperID != nil ? decision.stageIDs : oldGroup.stageIDs
            )
            didChangeGroup = true
        }
        if didChangeGroup {
            recomputeTotals()
        }
    }

    private func recomputeTotals() {
        var count = 0
        var bytes: Int64 = 0
        let excluded = excludedAssetIDs
        let staged = stagedAssetIDs
        let protectFav = protectFavorites
        for group in groups {
            let keeper = activeKeeperID(for: group)
            for asset in group.assets {
                guard asset.id != keeper else { continue }
                if !excluded.isEmpty && excluded.contains(asset.id) { continue }
                if !staged.isEmpty && staged.contains(asset.id) { continue }
                if asset.inProtectedAlbum { continue }
                if protectFav && asset.isFavorite { continue }
                count += 1
                bytes += max(0, asset.byteSize)
            }
        }
        totalStageableCount = count
        totalReclaimableBytes = bytes
    }

    private func setGroups(_ newGroups: [DuplicateGroup]) {
        groups = newGroups
        var map: [String: Int] = [:]
        map.reserveCapacity(newGroups.count)
        for (idx, grp) in newGroups.enumerated() {
            map[grp.id] = idx
        }
        groupIndexByID = map
    }

    private func setCachedRecords(_ newRecords: [ScannedItemRecord]) {
        cachedRecords = newRecords
        var map: [String: Int] = [:]
        map.reserveCapacity(newRecords.count)
        for (idx, rec) in newRecords.enumerated() {
            map[rec.asset.id] = idx
        }
        recordIndexByID = map
    }

    private func enrichSelectedGroupIfNeeded(_ group: DuplicateGroup) {
        let targetRecords: [ScannedItemRecord] = group.assets.compactMap { asset in
            guard asset.localFileURL == nil,
                  !enrichmentAttemptedIDs.contains(asset.id),
                  let idx = recordIndexByID[asset.id]
            else { return nil }
            let rec = cachedRecords[idx]
            guard rec.asset.byteSize == 0 || rec.exactSHA256 == nil else { return nil }
            return rec
        }
        guard !targetRecords.isEmpty else { return }
        for rec in targetRecords {
            enrichmentAttemptedIDs.insert(rec.asset.id)
        }

        enrichGroupTask?.cancel()
        let allowNet = allowICloudDownloads
        let scannerRef = scanner
        let targetGroupID = group.id

        enrichGroupTask = Task { [weak self] in
            let enriched = await scannerRef.enrichPhotoKitGroupResources(
                records: targetRecords,
                allowICloudDownloads: allowNet
            )
            guard let self, !Task.isCancelled, !enriched.isEmpty else { return }
            self.applyEnrichedResources(enriched, targetGroupIDs: [targetGroupID])
        }
    }

    private func sortGroups(_ input: [DuplicateGroup]) -> [DuplicateGroup] {
        guard input.count > 1 else { return input }
        let excluded = excludedAssetIDs
        let staged = stagedAssetIDs
        let protectFav = protectFavorites

        func bytesFor(_ g: DuplicateGroup) -> Int64 {
            let keeper = activeKeeperID(for: g)
            var sum: Int64 = 0
            for a in g.assets {
                guard a.id != keeper else { continue }
                if (!excluded.isEmpty && excluded.contains(a.id))
                    || (!staged.isEmpty && staged.contains(a.id))
                    || a.inProtectedAlbum
                    || (protectFav && a.isFavorite)
                { continue }
                sum += max(0, a.byteSize)
            }
            return sum
        }

        func pixelsFor(_ g: DuplicateGroup) -> Int64 {
            let keeper = activeKeeperID(for: g)
            var sum: Int64 = 0
            for a in g.assets where a.id != keeper {
                sum += max(0, a.pixelCount)
            }
            return sum
        }

        switch sortOrder {
        case .reclaimableBytes:
            let keyed = input.map { ($0, bytesFor($0), pixelsFor($0)) }
            return keyed.sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                if lhs.2 != rhs.2 { return lhs.2 > rhs.2 }
                if lhs.0.assets.count != rhs.0.assets.count { return lhs.0.assets.count > rhs.0.assets.count }
                return lhs.0.id < rhs.0.id
            }.map(\.0)
        case .similarity:
            let keyed = input.map { ($0, bytesFor($0)) }
            return keyed.sorted { lhs, rhs in
                if lhs.0.similarityPercent != rhs.0.similarityPercent {
                    return lhs.0.similarityPercent > rhs.0.similarityPercent
                }
                return lhs.1 > rhs.1
            }.map(\.0)
        case .itemCount:
            let keyed = input.map { ($0, bytesFor($0)) }
            return keyed.sorted { lhs, rhs in
                if lhs.0.assets.count != rhs.0.assets.count {
                    return lhs.0.assets.count > rhs.0.assets.count
                }
                return lhs.1 > rhs.1
            }.map(\.0)
        case .newestDate:
            let keyed = input.map { g in
                (g, g.assets.compactMap(\.creationDate).max() ?? .distantPast)
            }
            return keyed.sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                return lhs.0.id < rhs.0.id
            }.map(\.0)
        }
    }
}
