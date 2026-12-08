import AppKit
import AVFoundation
import DedupeEngine
import Foundation
import ImageIO
import Observation
import Photos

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
            groups = sortGroups(groups)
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
    private(set) var progress: ScanProgress?
    private(set) var groups: [DuplicateGroup] = []
    private(set) var scannedAssetCount = 0
    private(set) var cacheHitCount = 0
    private(set) var skippedICloudCount = 0
    private(set) var hasCompletedScan = false
    private(set) var lastScanAllowedICloud: Bool?
    private(set) var availableAlbums: [UserAlbumInfo] = []

    var selectedGroupID: String? {
        didSet {
            if let g = groups.first(where: { $0.id == selectedGroupID }) {
                selectedAnchorAssetID = activeKeeperID(for: g)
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

    private var selectedAnchorAssetID: String?
    private var cachedRecords: [ScannedItemRecord] = []
    private var protectedAlbumAssetIDs: Set<String> = []
    private var scanTask: Task<Void, Never>?
    private var reclusterTask: Task<Void, Never>?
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

    var selectedGroup: DuplicateGroup? {
        guard let id = selectedGroupID else { return groups.first }
        return groups.first(where: { $0.id == id }) ?? groups.first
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
            excludedAssetIDs: excludedAssetIDs.union(stagedAssetIDs),
            protectFavorites: protectFavorites
        )
    }

    func reclaimableBytes(for group: DuplicateGroup) -> Int64 {
        group.reclaimableBytes(
            overrideKeeperID: activeKeeperID(for: group),
            excludedAssetIDs: excludedAssetIDs.union(stagedAssetIDs),
            protectFavorites: protectFavorites
        )
    }

    var totalStageableCount: Int {
        groups.reduce(0) { $0 + stageableAssets(for: $1).count }
    }

    var totalReclaimableBytes: Int64 {
        groups.reduce(0) { $0 + reclaimableBytes(for: $1) }
    }

    func setKeeper(_ asset: CandidateAsset, in group: DuplicateGroup) {
        guard !asset.isCorrupt else { return }
        for member in group.assets {
            preferredKeeperAssetIDs.remove(member.id)
        }
        preferredKeeperAssetIDs.insert(asset.id)
        excludedAssetIDs.remove(asset.id)
        selectedAnchorAssetID = asset.id
    }

    func toggleExclusion(for asset: CandidateAsset) {
        if excludedAssetIDs.contains(asset.id) {
            excludedAssetIDs.remove(asset.id)
        } else {
            excludedAssetIDs.insert(asset.id)
        }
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
        if panel.runModal() == .OK, let url = panel.url {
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
                    let albums = await stagerRef.fetchUserAlbums()
                    let lockedIDs = await stagerRef.assetIDs(inAlbumsWithIDs: albumIDs)
                    self?.availableAlbums = albums
                    self?.protectedAlbumAssetIDs = lockedIDs
                    self?.lastScanAllowedICloud = allowNet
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
                    self?.protectedAlbumAssetIDs = []
                    self?.lastScanAllowedICloud = nil
                }

                guard let self, !Task.isCancelled else {
                    self?.isScanning = false
                    self?.progress = nil
                    return
                }

                self.cachedRecords = session.records
                let ordered = self.sortGroups(session.groups)
                self.groups = ordered
                self.scannedAssetCount = session.scannedCount
                self.cacheHitCount = session.cacheHitCount
                self.skippedICloudCount = session.skippedICloudCount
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
                cachedRecords.removeAll { trashedIDs.contains($0.asset.id) }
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
            let cost = max(1024, Int(loaded.size.width * loaded.size.height * 4))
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
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }.value
    }

    private func loadPhotoKitThumbnail(localIdentifier: String, targetPixelSize: Int) async -> NSImage? {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let phAsset = fetched.firstObject else { return nil }

        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .fast
        opts.isNetworkAccessAllowed = allowICloudDownloads

        return await withCheckedContinuation { continuation in
            final class Once: @unchecked Sendable { var done = false }
            let once = Once()
            PHImageManager.default().requestImage(
                for: phAsset,
                targetSize: CGSize(width: targetPixelSize, height: targetPixelSize),
                contentMode: .aspectFit,
                options: opts
            ) { image, info in
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                guard !degraded, !once.done else { return }
                once.done = true
                continuation.resume(returning: image)
            }
        }
    }

    // MARK: - Off-Main-Actor Re-clustering & On-Demand Vision Backfill

    private func resetResults() {
        reclusterTask?.cancel()
        cachedRecords = []
        groups = []
        preferredKeeperAssetIDs = []
        excludedAssetIDs = []
        stagedAssetIDs = []
        selectedGroupID = nil
        selectedAnchorAssetID = nil
        skippedICloudCount = 0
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
                self.cachedRecords = enriched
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

    private func scheduleRecluster(debounced: Bool) {
        guard !cachedRecords.isEmpty else {
            groups = []
            selectedGroupID = nil
            return
        }

        reclusterTask?.cancel()
        let recordsSnapshot = cachedRecords
        let algo = algorithm
        let minSim = Int(similarity.rounded())
        let rot = matchRotations
        let policy = currentPolicy
        let lockedIDs = protectedAlbumAssetIDs

        reclusterTask = Task { [weak self] in
            if debounced {
                try? await Task.sleep(for: .milliseconds(35))
            }
            guard !Task.isCancelled else { return }

            let computed = await Task.detached(priority: .userInitiated) {
                PhotoLibraryScanner.recluster(
                    records: recordsSnapshot,
                    algorithm: algo,
                    minSimilarityPercent: minSim,
                    matchRotations: rot,
                    policy: policy,
                    protectedAlbumAssetIDs: lockedIDs
                )
            }.value

            guard let self, !Task.isCancelled else { return }
            let sorted = self.sortGroups(computed)
            let previousID = self.selectedGroupID
            let anchorAsset = self.selectedAnchorAssetID

            self.groups = sorted
            if let previousID, sorted.contains(where: { $0.id == previousID }) {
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

    private func sortGroups(_ input: [DuplicateGroup]) -> [DuplicateGroup] {
        switch sortOrder {
        case .reclaimableBytes:
            return input.sorted { lhs, rhs in
                let lb = reclaimableBytes(for: lhs)
                let rb = reclaimableBytes(for: rhs)
                if lb != rb { return lb > rb }
                return lhs.id < rhs.id
            }
        case .similarity:
            return input.sorted { lhs, rhs in
                if lhs.similarityPercent != rhs.similarityPercent {
                    return lhs.similarityPercent > rhs.similarityPercent
                }
                return reclaimableBytes(for: lhs) > reclaimableBytes(for: rhs)
            }
        case .itemCount:
            return input.sorted { lhs, rhs in
                if lhs.assets.count != rhs.assets.count {
                    return lhs.assets.count > rhs.assets.count
                }
                return reclaimableBytes(for: lhs) > reclaimableBytes(for: rhs)
            }
        case .newestDate:
            return input.sorted { lhs, rhs in
                let ld = lhs.assets.compactMap(\.creationDate).max() ?? .distantPast
                let rd = rhs.assets.compactMap(\.creationDate).max() ?? .distantPast
                if ld != rd { return ld > rd }
                return lhs.id < rhs.id
            }
        }
    }
}
