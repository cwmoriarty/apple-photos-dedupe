import AppKit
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

@MainActor
@Observable
final class ScanViewModel {
    // MARK: - User Settings
    var sourceMode: ScanSourceMode = .photosLibrary {
        didSet {
            if oldValue != sourceMode {
                resetResults()
            }
        }
    }
    var selectedFolderURL: URL?
    var algorithm: PerceptualAlgorithm = .pHash {
        didSet { reclusterIfAvailable() }
    }
    var similarity: Double = 92 {
        didSet { reclusterIfAvailable() }
    }
    var matchRotations: Bool = true {
        didSet { reclusterIfAvailable() }
    }
    var protectFavorites: Bool = true {
        didSet { reclusterIfAvailable() }
    }
    var allowICloudDownloads: Bool = false
    var timePreference: TimestampPreference = .oldest {
        didSet { reclusterIfAvailable() }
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
    private(set) var hasCompletedScan = false
    private(set) var availableAlbums: [UserAlbumInfo] = []

    var selectedGroupID: String?
    var keeperOverrides: [String: String] = [:]
    var statusBanner: String?
    var errorMessage: String?
    var photosAccessDenied = false

    private var cachedRecords: [ScannedItemRecord] = []
    private var protectedAlbumAssetIDs: Set<String> = []
    private var scanTask: Task<Void, Never>?
    private let scanner = PhotoLibraryScanner()
    private let stager = PhotoAlbumStager()
    private var thumbnailCache: [String: NSImage] = [:]

    var currentPolicy: KeepPolicy {
        KeepPolicy(protectFavorites: protectFavorites, timePreference: timePreference)
    }

    var selectedGroup: DuplicateGroup? {
        guard let id = selectedGroupID else { return groups.first }
        return groups.first(where: { $0.id == id }) ?? groups.first
    }

    func activeKeeperID(for group: DuplicateGroup) -> String {
        if let override = keeperOverrides[group.id],
           let asset = group.assets.first(where: { $0.id == override }),
           !asset.isCorrupt
        {
            return override
        }
        return group.keeperID
    }

    func stageableAssets(for group: DuplicateGroup) -> [CandidateAsset] {
        group.stageableAssets(
            overrideKeeperID: activeKeeperID(for: group),
            protectFavorites: protectFavorites
        )
    }

    var totalStageableCount: Int {
        groups.reduce(0) { $0 + stageableAssets(for: $1).count }
    }

    var totalReclaimableBytes: Int64 {
        groups.reduce(0) { $0 + $1.reclaimableBytes(overrideKeeperID: activeKeeperID(for: $1), protectFavorites: protectFavorites) }
    }

    func setKeeper(_ asset: CandidateAsset, in group: DuplicateGroup) {
        guard !asset.isCorrupt else { return }
        keeperOverrides[group.id] = asset.id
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

        isScanning = true
        errorMessage = nil
        statusBanner = nil
        photosAccessDenied = false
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
                }

                guard let self, !Task.isCancelled else {
                    self?.isScanning = false
                    self?.progress = nil
                    return
                }

                self.cachedRecords = session.records
                self.groups = session.groups
                self.scannedAssetCount = session.scannedCount
                self.cacheHitCount = session.cacheHitCount
                self.hasCompletedScan = true
                self.selectedGroupID = session.groups.first?.id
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
                if added > 0 {
                    statusBanner = "Staged \(added) duplicate \(added == 1 ? "item" : "items") into \"\(PhotoAlbumStager.defaultAlbumTitle)\" in Apple Photos."
                } else {
                    statusBanner = "All selected candidates are already in \"\(PhotoAlbumStager.defaultAlbumTitle)\"."
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        case .localFolder:
            guard let folderURL = selectedFolderURL else { return }
            let didAccess = folderURL.startAccessingSecurityScopedResource()
            defer { if didAccess { folderURL.stopAccessingSecurityScopedResource() } }

            var trashedIDs = Set<String>()
            for asset in assets {
                guard let url = asset.localFileURL else { continue }
                do {
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    trashedIDs.insert(asset.id)
                } catch {
                    errorMessage = "Could not move \(asset.filename) to Trash: \(error.localizedDescription)"
                }
            }
            if !trashedIDs.isEmpty {
                cachedRecords.removeAll { trashedIDs.contains($0.asset.id) }
                reclusterIfAvailable()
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
        let cacheKey = "\(asset.id):\(targetPixelSize)"
        if let cached = thumbnailCache[cacheKey] {
            return cached
        }

        let loaded: NSImage?
        if let fileURL = asset.localFileURL {
            loaded = await loadFileThumbnail(at: fileURL, maxPixelSize: targetPixelSize)
        } else {
            loaded = await loadPhotoKitThumbnail(localIdentifier: asset.id, targetPixelSize: targetPixelSize)
        }

        if let loaded {
            thumbnailCache[cacheKey] = loaded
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
                if let (cg, _) = try? await gen.image(at: .zero) {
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

    // MARK: - Re-clustering

    private func resetResults() {
        cachedRecords = []
        groups = []
        keeperOverrides = [:]
        selectedGroupID = nil
        hasCompletedScan = false
        statusBanner = nil
        errorMessage = nil
    }

    private func refreshProtectedAlbumsAndRecluster() async {
        guard sourceMode == .photosLibrary else { return }
        protectedAlbumAssetIDs = await stager.assetIDs(inAlbumsWithIDs: protectedAlbumIDs)
        reclusterIfAvailable()
    }

    private func reclusterIfAvailable() {
        guard !cachedRecords.isEmpty else { return }
        let updated = PhotoLibraryScanner.recluster(
            records: cachedRecords,
            algorithm: algorithm,
            minSimilarityPercent: Int(similarity.rounded()),
            matchRotations: matchRotations,
            policy: currentPolicy,
            protectedAlbumAssetIDs: protectedAlbumAssetIDs
        )
        groups = updated
        if let selected = selectedGroupID, updated.contains(where: { $0.id == selected }) {
            // Preserve selection
        } else {
            selectedGroupID = updated.first?.id
        }
    }
}
