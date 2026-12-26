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
            if let cur = selectedGroupID,
               !visibleGroups.contains(where: { $0.id == cur })
            {
                selectedGroupID = visibleGroups.first?.id
            }
        }
    }

    var visibleGroups: [DuplicateGroup] {
        switch filterMode {
        case .all:
            return groups
        case .exact:
            return groups.filter { $0.matchTier == .exactSHA256 }
        case .visual:
            return groups.filter { $0.matchTier == .perceptualImage }
        case .video:
            return groups.filter { $0.matchTier == .videoKeyframes }
        case .unstaged:
            return groups.filter { !stageableAssets(for: $0).isEmpty }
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

    var statusBanner: String?
    var errorMessage: String?
    var photosAccessDenied = false
    var loupeCandidate: CandidateAsset?
    var confirmTrashSelectedGroup = false
    private(set) var isModalPanelOpen = false

    private var selectedAnchorAssetID: String?
    @ObservationIgnored private var cachedRecords: [ScannedItemRecord] = []
    @ObservationIgnored private var recordIndexByID: [String: Int] = [:]
    @ObservationIgnored private var groupIndexByID: [String: Int] = [:]
    private var protectedAlbumAssetIDs: Set<String> = []
    private var scanTask: Task<Void, Never>?
    private var reclusterTask: Task<Void, Never>?
    private var enrichGroupTask: Task<Void, Never>?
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
            let groupsSnapshot = Array(groups.prefix(120))
            isExporting = true
            Task { [weak self] in
                guard let self else { return }
                defer { self.isExporting = false }
                var thumbs: [String: Data] = [:]
                thumbs.reserveCapacity(groupsSnapshot.count * 2)
                for grp in groupsSnapshot {
                    for asset in grp.assets where thumbs[asset.id] == nil {
                        if let img = await self.thumbnail(for: asset, targetPixelSize: 320),
                           let jpeg = Self.encodeJPEGThumbnail(img, quality: 0.78)
                        {
                            thumbs[asset.id] = jpeg
                        }
                    }
                }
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
            selectedFolderURL = url
            resetResults()
        }
    }

    func loadUserAlbumsIfAuthorized() async {
        let status = await stager.authorizationStatus()
        if status == .authorized || status == .limited {
            availableAlbums = await stager.fetchUserAlbums()
        }
    }

    func startScan() {
        guard !isScanning else { return }
        if sourceMode == .localFolder && selectedFolderURL == nil {
            chooseFolder()
            guard selectedFolderURL != nil else { return }
        }

        reclusterTask?.cancel()
        isScanning = true
        errorMessage = nil
        statusBanner = nil
        photosAccessDenied = false
        stagedAssetIDs.removeAll()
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
                    statusBanner = "Staged \(added) duplicate \(added == 1 ? "item" : "items") into \"\(PhotoAlbumStager.defaultAlbumTitle)\" in Apple Photos."
                } else {
                    statusBanner = "Selected items are already in \"\(PhotoAlbumStager.defaultAlbumTitle)\"."
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        case .localFolder:
            guard let folderURL = selectedFolderURL else { return }
            let didAccess = folderURL.startAccessingSecurityScopedResource()
            defer { if didAccess { folderURL.stopAccessingSecurityScopedResource() } }

            let rootRealPath = folderURL.resolvingSymlinksInPath().standardizedFileURL.path
            let rootPrefix = rootRealPath.hasSuffix("/") ? rootRealPath : (rootRealPath + "/")

            var trashedIDs = Set<String>()
            for asset in assets {
                guard let url = asset.localFileURL else { continue }
                let vals = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                guard vals?.isSymbolicLink != true, vals?.isRegularFile == true else { continue }
                let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolved.hasPrefix(rootPrefix) else { continue }

                do {
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    trashedIDs.insert(asset.id)
                } catch {
                    errorMessage = "Could not move \(asset.filename) to Trash: \(error.localizedDescription)"
                }
            }
            if !trashedIDs.isEmpty {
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
        setCachedRecords([])
        setGroups([])
        totalStageableCount = 0
        totalReclaimableBytes = 0
        preferredKeeperAssetIDs = []
        excludedAssetIDs = []
        stagedAssetIDs = []
        selectedGroupID = nil
        selectedAnchorAssetID = nil
        loupeCandidate = nil
        confirmTrashSelectedGroup = false
        skippedICloudCount = 0
        lastScanElapsedSeconds = 0
        filterMode = .all
        lastScanAllowedICloud = nil
        hasCompletedScan = false
        statusBanner = nil
        errorMessage = nil
        thumbnailCache.removeAllObjects()
    }

    private func handleAlgorithmChange() {
        guard !cachedRecords.isEmpty, !isScanning else { return }
        if algorithm == .visionFeaturePrint {
            let needsBackfill = cachedRecords.contains { rec in
                rec.asset.mediaKind != .video
                    && !rec.signature.isCorrupt
                    && !rec.signature.isSkippedICloud
                    && rec.signature.visionPrints.isEmpty
            }
            if needsBackfill {
                runVisionBackfill()
                return
            }
        }
        scheduleRecluster(debounced: false)
    }

    private func runVisionBackfill() {
        reclusterTask?.cancel()
        isScanning = true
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
                  let idx = recordIndexByID[asset.id]
            else { return nil }
            let rec = cachedRecords[idx]
            guard rec.asset.byteSize == 0 || rec.exactSHA256 == nil else { return nil }
            return rec
        }
        guard !targetRecords.isEmpty else { return }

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

            for (assetID, info) in enriched {
                guard let idx = self.recordIndexByID[assetID], idx < self.cachedRecords.count else { continue }
                let rec = self.cachedRecords[idx]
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
                self.cachedRecords[idx] = ScannedItemRecord(asset: updatedAsset, exactSHA256: newSHA, signature: rec.signature)
            }

            if let gIdx = self.groupIndexByID[targetGroupID], gIdx < self.groups.count {
                let oldGroup = self.groups[gIdx]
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

                let decision = self.currentPolicy.selectDuplicatesToStage(in: rawUpdatedAssets)
                let newKeeperID = decision.keeperID ?? oldGroup.keeperID
                let orderedUpdatedAssets = rawUpdatedAssets.sorted { lhs, rhs in
                    if lhs.id == newKeeperID { return true }
                    if rhs.id == newKeeperID { return false }
                    if lhs.formatFidelity != rhs.formatFidelity { return lhs.formatFidelity > rhs.formatFidelity }
                    if lhs.pixelCount != rhs.pixelCount { return lhs.pixelCount > rhs.pixelCount }
                    return lhs.byteSize > rhs.byteSize
                }

                let shas = Set(orderedUpdatedAssets.compactMap { a -> String? in
                    guard let idx = self.recordIndexByID[a.id], idx < self.cachedRecords.count else { return nil }
                    return self.cachedRecords[idx].exactSHA256
                })
                let allHaveSHA = orderedUpdatedAssets.allSatisfy { a in
                    guard let idx = self.recordIndexByID[a.id], idx < self.cachedRecords.count else { return false }
                    return self.cachedRecords[idx].exactSHA256 != nil
                }
                let isExact = allHaveSHA && shas.count == 1
                self.groups[gIdx] = DuplicateGroup(
                    id: oldGroup.id,
                    matchTier: isExact ? .exactSHA256 : oldGroup.matchTier,
                    similarityPercent: isExact ? 100 : oldGroup.similarityPercent,
                    assets: orderedUpdatedAssets,
                    keeperID: newKeeperID,
                    stageIDs: decision.keeperID != nil ? decision.stageIDs : oldGroup.stageIDs
                )
                self.recomputeTotals()
            }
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

        switch sortOrder {
        case .reclaimableBytes:
            let keyed = input.map { ($0, bytesFor($0)) }
            return keyed.sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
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
