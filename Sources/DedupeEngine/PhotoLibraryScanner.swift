import AppKit
import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import Photos

/// Safety invariant: PHAsset instances returned by PhotoKit fetch results are immutable value snapshots.
private struct SendablePHAsset: @unchecked Sendable {
    let asset: PHAsset
}

private final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastEmit: TimeInterval = 0
    private let minInterval: TimeInterval = 0.045
    private let handler: (@Sendable (ScanProgress) -> Void)?

    init(_ handler: (@Sendable (ScanProgress) -> Void)?) {
        self.handler = handler
    }

    func emit(phase: String, completed: Int, total: Int, force: Bool = false) {
        guard let handler else { return }
        let now = ProcessInfo.processInfo.systemUptime
        var shouldSend = false
        lock.lock()
        if force || completed >= total || completed <= 1 || (now - lastEmit) >= minInterval {
            lastEmit = now
            shouldSend = true
        }
        lock.unlock()
        if shouldSend {
            handler(ScanProgress(phase: phase, completed: completed, total: total))
        }
    }
}

public actor PhotoLibraryScanner {
    private let cacheStore: HashCacheStore?
    private let stager = PhotoAlbumStager()

    private static let supportedImageExtensions: Set<String> = [
        "jpg", "jpeg", "jpe", "png", "heic", "heif", "avif", "tif", "tiff", "bmp", "webp",
        "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2",
    ]
    private static let supportedVideoExtensions: Set<String> = [
        "mov", "mp4", "m4v",
    ]

    private static var workerLimit: Int {
        min(8, max(2, ProcessInfo.processInfo.activeProcessorCount))
    }

    public init(cacheStore: HashCacheStore? = nil) {
        self.cacheStore = cacheStore ?? (try? HashCacheStore())
    }

    // MARK: - Re-cluster cached records on UI slider/picker changes

    public nonisolated static func recluster(
        records: [ScannedItemRecord],
        algorithm: PerceptualAlgorithm,
        minSimilarityPercent: Int,
        matchRotations: Bool,
        policy: KeepPolicy,
        protectedAlbumAssetIDs: Set<String> = []
    ) -> [DuplicateGroup] {
        let usableRecords = records.filter { !$0.signature.isSkippedICloud }
        guard usableRecords.count >= 2 else { return [] }

        let enrichedRecords: [ScannedItemRecord] = usableRecords.map { rec in
            let shouldLock = protectedAlbumAssetIDs.contains(rec.asset.id) || rec.asset.inProtectedAlbum
            guard shouldLock != rec.asset.inProtectedAlbum else { return rec }
            let updated = CandidateAsset(
                id: rec.asset.id,
                filename: rec.asset.filename,
                pixelWidth: rec.asset.pixelWidth,
                pixelHeight: rec.asset.pixelHeight,
                byteSize: rec.asset.byteSize,
                duration: rec.asset.duration,
                creationDate: rec.asset.creationDate,
                modificationDate: rec.asset.modificationDate,
                formatFidelity: rec.asset.formatFidelity,
                mediaKind: rec.asset.mediaKind,
                isFavorite: rec.asset.isFavorite,
                inProtectedAlbum: shouldLock,
                hasLocation: rec.asset.hasLocation,
                isCorrupt: rec.asset.isCorrupt,
                localFileURL: rec.asset.localFileURL
            )
            return ScannedItemRecord(asset: updated, exactSHA256: rec.exactSHA256, signature: rec.signature)
        }

        let byID = Dictionary(uniqueKeysWithValues: enrichedRecords.map { ($0.asset.id, $0) })
        let indexByID = Dictionary(uniqueKeysWithValues: enrichedRecords.enumerated().map { ($0.element.asset.id, $0.offset) })
        var parent = Array(0..<enrichedRecords.count)
        var tierByRoot = Array(repeating: MatchTier.perceptualImage, count: enrichedRecords.count)
        var simByRoot = Array(repeating: 100, count: enrichedRecords.count)

        func find(_ x: Int) -> Int {
            var r = x
            while parent[r] != r { r = parent[r] }
            var c = x
            while c != r {
                let n = parent[c]
                parent[c] = r
                c = n
            }
            return r
        }

        func unite(_ a: Int, _ b: Int, tier: MatchTier, sim: Int) {
            let ra = find(a)
            let rb = find(b)
            if ra == rb {
                simByRoot[ra] = min(simByRoot[ra], sim)
                if tier == .videoKeyframes { tierByRoot[ra] = .videoKeyframes }
                else if tier == .perceptualImage && tierByRoot[ra] == .exactSHA256 { tierByRoot[ra] = .perceptualImage }
                return
            }
            parent[rb] = ra
            simByRoot[ra] = min(min(simByRoot[ra], simByRoot[rb]), sim)
            if tier == .videoKeyframes || tierByRoot[ra] == .videoKeyframes || tierByRoot[rb] == .videoKeyframes {
                tierByRoot[ra] = .videoKeyframes
            } else if tier == .perceptualImage || tierByRoot[ra] == .perceptualImage || tierByRoot[rb] == .perceptualImage {
                tierByRoot[ra] = .perceptualImage
            } else {
                tierByRoot[ra] = .exactSHA256
            }
        }

        // 1. Tier 1: Exact SHA-256 buckets
        var shaBuckets: [String: [Int]] = [:]
        for (idx, rec) in enrichedRecords.enumerated() {
            if let sha = rec.exactSHA256, !sha.isEmpty {
                shaBuckets[sha, default: []].append(idx)
            }
        }
        for indices in shaBuckets.values where indices.count >= 2 {
            for k in 1..<indices.count {
                unite(indices[0], indices[k], tier: .exactSHA256, sim: 100)
            }
        }

        // 2. Tier 2: Perceptual Image & Live Photo star-pivot BK-Tree clustering
        let imageItems: [(id: String, sig: ImageSignature)] = enrichedRecords.compactMap { rec in
            guard rec.asset.mediaKind != .video, !rec.signature.isCorrupt else { return nil }
            return (rec.asset.id, rec.signature)
        }
        let imageClusters = BKTreeClusterer.cluster(
            items: imageItems,
            algorithm: algorithm,
            minSimilarityPercent: minSimilarityPercent,
            matchRotations: matchRotations
        )
        for cluster in imageClusters {
            let indices = cluster.memberIDs.compactMap { indexByID[$0] }
            guard let first = indices.first else { continue }
            // Check whether every member shares the exact same non-nil SHA-256
            let shas = Set(indices.compactMap { enrichedRecords[$0].exactSHA256 })
            let allExact = shas.count == 1 && indices.allSatisfy { enrichedRecords[$0].exactSHA256 != nil }
            let tier: MatchTier = allExact ? .exactSHA256 : .perceptualImage
            let sim = allExact ? 100 : cluster.similarityPercent
            for idx in indices.dropFirst() {
                unite(first, idx, tier: tier, sim: sim)
            }
        }

        // 3. Tier 3: Video keyframe star-pivot matching with duration pre-filter
        let videoIndices = enrichedRecords.enumerated().compactMap { idx, rec -> Int? in
            (rec.asset.mediaKind == .video && !rec.signature.isCorrupt) ? idx : nil
        }
        var videoAssigned = Set<Int>()
        for i in 0..<videoIndices.count {
            let idxA = videoIndices[i]
            guard !videoAssigned.contains(idxA) else { continue }
            let recA = enrichedRecords[idxA]
            var matchedPeers: [(Int, Int)] = []
            for j in (i + 1)..<videoIndices.count {
                let idxB = videoIndices[j]
                guard !videoAssigned.contains(idxB) else { continue }
                let recB = enrichedRecords[idxB]
                let tol = max(1.5, max(recA.asset.duration, recB.asset.duration) * 0.08)
                guard abs(recA.asset.duration - recB.asset.duration) <= tol else { continue }
                let sim = PerceptualHasher.similarityPercent(
                    recA.signature,
                    recB.signature,
                    algorithm: .pHash,
                    matchRotations: matchRotations
                )
                if sim >= minSimilarityPercent {
                    matchedPeers.append((idxB, sim))
                }
            }
            if !matchedPeers.isEmpty {
                videoAssigned.insert(idxA)
                for (peerIdx, sim) in matchedPeers {
                    videoAssigned.insert(peerIdx)
                    let bothExact = (recA.exactSHA256 != nil && recA.exactSHA256 == enrichedRecords[peerIdx].exactSHA256)
                    unite(idxA, peerIdx, tier: bothExact ? .exactSHA256 : .videoKeyframes, sim: bothExact ? 100 : sim)
                }
            }
        }

        // Assemble final DuplicateGroups with KeepPolicy ranking
        var componentIndices: [Int: [Int]] = [:]
        for i in 0..<enrichedRecords.count {
            componentIndices[find(i), default: []].append(i)
        }

        var groups: [DuplicateGroup] = []
        for (root, memberIdxs) in componentIndices where memberIdxs.count >= 2 {
            let assets = memberIdxs.compactMap { byID[enrichedRecords[$0].asset.id]?.asset }
            let decision = policy.selectDuplicatesToStage(in: assets)
            guard let keeperID = decision.keeperID else { continue }
            let orderedAssets = assets.sorted { lhs, rhs in
                if lhs.id == keeperID { return true }
                if rhs.id == keeperID { return false }
                if lhs.formatFidelity != rhs.formatFidelity { return lhs.formatFidelity > rhs.formatFidelity }
                return lhs.pixelCount > rhs.pixelCount
            }
            let shas = Set(memberIdxs.compactMap { enrichedRecords[$0].exactSHA256 })
            let isAllExact = shas.count == 1 && memberIdxs.allSatisfy { enrichedRecords[$0].exactSHA256 != nil }
            groups.append(DuplicateGroup(
                matchTier: isAllExact ? .exactSHA256 : tierByRoot[root],
                similarityPercent: isAllExact ? 100 : simByRoot[root],
                assets: orderedAssets,
                keeperID: keeperID,
                stageIDs: decision.stageIDs
            ))
        }

        return groups.sorted { lhs, rhs in
            let lBytes = lhs.reclaimableBytes(protectFavorites: policy.protectFavorites)
            let rBytes = rhs.reclaimableBytes(protectFavorites: policy.protectFavorites)
            if lBytes != rBytes { return lBytes > rBytes }
            return lhs.id < rhs.id
        }
    }

    // MARK: - On-Demand Apple Vision Backfill

    /// Computes and caches 4-orientation Apple Vision feature prints for any already-scanned image records missing them.
    public func backfillVisionSignatures(
        for records: [ScannedItemRecord],
        folderURL: URL?,
        allowICloudDownloads: Bool,
        onProgress: (@Sendable (ScanProgress) -> Void)? = nil
    ) async throws -> [ScannedItemRecord] {
        let didAccess = folderURL?.startAccessingSecurityScopedResource() ?? false
        defer {
            if didAccess { folderURL?.stopAccessingSecurityScopedResource() }
        }

        let missingIndices = records.enumerated().compactMap { idx, rec -> Int? in
            guard rec.asset.mediaKind != .video,
                  !rec.signature.isCorrupt,
                  !rec.signature.isSkippedICloud,
                  rec.signature.visionPrints.isEmpty
            else { return nil }
            return idx
        }
        guard !missingIndices.isEmpty else { return records }

        let total = missingIndices.count
        let throttle = ProgressThrottle(onProgress)
        throttle.emit(phase: "Extracting Apple Vision prints…", completed: 0, total: total, force: true)

        var updatedRecords = records
        var pendingUpserts: [CacheUpsertEntry] = []
        var completed = 0
        let limit = Self.workerLimit

        try await withThrowingTaskGroup(of: (Int, [Data]).self) { group in
            var nextCursor = 0
            while nextCursor < min(limit, missingIndices.count) {
                let recIdx = missingIndices[nextCursor]
                let rec = records[recIdx]
                nextCursor += 1
                group.addTask {
                    try Task.checkCancellation()
                    let prints = await Self.extractVisionPrintsForRecord(rec, allowNetworkAccess: allowICloudDownloads)
                    return (recIdx, prints)
                }
            }

            while let (recIdx, prints) = try await group.next() {
                try Task.checkCancellation()
                completed += 1
                let rec = updatedRecords[recIdx]
                if !prints.isEmpty {
                    let oldSig = rec.signature
                    let newSig = ImageSignature(
                        pHashes: oldSig.pHashes,
                        dHashes: oldSig.dHashes,
                        wHashes: oldSig.wHashes,
                        visionPrints: prints,
                        videoFrameHashes: oldSig.videoFrameHashes,
                        videoRotationalFrameHashes: oldSig.videoRotationalFrameHashes,
                        isCorrupt: oldSig.isCorrupt,
                        isSkippedICloud: oldSig.isSkippedICloud
                    )
                    updatedRecords[recIdx] = ScannedItemRecord(asset: rec.asset, exactSHA256: rec.exactSHA256, signature: newSig)
                    let modTS = (rec.asset.modificationDate ?? rec.asset.creationDate ?? Date(timeIntervalSince1970: 0)).timeIntervalSince1970
                    pendingUpserts.append(CacheUpsertEntry(
                        assetID: rec.asset.id,
                        modificationTimestamp: modTS,
                        byteSize: rec.asset.byteSize,
                        pixelWidth: rec.asset.pixelWidth,
                        pixelHeight: rec.asset.pixelHeight,
                        duration: rec.asset.duration,
                        filename: rec.asset.filename,
                        partialSHA256: nil,
                        fullSHA256: rec.exactSHA256,
                        signature: newSig
                    ))
                    if pendingUpserts.count >= 200 {
                        try? await cacheStore?.upsertBatch(pendingUpserts)
                        pendingUpserts.removeAll(keepingCapacity: true)
                    }
                }
                throttle.emit(phase: "Apple Vision: \(rec.asset.filename)", completed: completed, total: total)

                if nextCursor < missingIndices.count {
                    let nextRecIdx = missingIndices[nextCursor]
                    let nextRec = records[nextRecIdx]
                    nextCursor += 1
                    group.addTask {
                        try Task.checkCancellation()
                        let prints = await Self.extractVisionPrintsForRecord(nextRec, allowNetworkAccess: allowICloudDownloads)
                        return (nextRecIdx, prints)
                    }
                }
            }
        }

        if !pendingUpserts.isEmpty {
            try? await cacheStore?.upsertBatch(pendingUpserts)
        }
        return updatedRecords
    }

    private static func extractVisionPrintsForRecord(_ record: ScannedItemRecord, allowNetworkAccess: Bool) async -> [Data] {
        if let fileURL = record.asset.localFileURL {
            return PerceptualHasher.extractVisionPrints(for: fileURL)
        }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [record.asset.id], options: nil)
        guard let phAsset = fetched.firstObject else { return [] }
        let fetchedImg = await requestPhotoKitCGImage(phAsset, allowNetworkAccess: allowNetworkAccess)
        guard let cg = fetchedImg.cgImage else { return [] }
        return PerceptualHasher.extractVisionPrints(for: cg)
    }

    // MARK: - Local Folder Scan

    public func scanLocalFolder(
        at folderURL: URL,
        algorithm: PerceptualAlgorithm,
        minSimilarityPercent: Int,
        matchRotations: Bool,
        policy: KeepPolicy,
        onProgress: (@Sendable (ScanProgress) -> Void)? = nil
    ) async throws -> ScanSession {
        let didAccess = folderURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess { folderURL.stopAccessingSecurityScopedResource() }
        }

        let rootRealPath = folderURL.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = rootRealPath.hasSuffix("/") ? rootRealPath : (rootRealPath + "/")

        let resourceKeys: [URLResourceKey] = [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
            .contentModificationDateKey,
            .creationDateKey,
        ]
        let enumerator = FileManager.default.enumerator(
            at: folderURL,
            includingPropertiesForKeys: resourceKeys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        )

        struct FileMeta: Sendable {
            let url: URL
            let id: String
            let byteSize: Int64
            let modDate: Date
            let creationDate: Date?
            let isVideo: Bool
        }

        var metas: [FileMeta] = []
        var sizeCounts: [Int64: Int] = [:]

        while let fileURL = enumerator?.nextObject() as? URL {
            try Task.checkCancellation()
            let vals = try? fileURL.resourceValues(forKeys: Set(resourceKeys))
            if vals?.isSymbolicLink == true {
                enumerator?.skipDescendants()
                continue
            }
            guard vals?.isRegularFile == true else { continue }

            let resolvedPath = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolvedPath == rootRealPath || resolvedPath.hasPrefix(rootPrefix) else { continue }

            let ext = fileURL.pathExtension.lowercased()
            let isImg = Self.supportedImageExtensions.contains(ext)
            let isVid = Self.supportedVideoExtensions.contains(ext)
            guard isImg || isVid else { continue }

            let size = Int64(vals?.fileSize ?? 0)
            let mod = vals?.contentModificationDate ?? Date(timeIntervalSince1970: 0)
            metas.append(FileMeta(
                url: fileURL,
                id: resolvedPath,
                byteSize: size,
                modDate: mod,
                creationDate: vals?.creationDate,
                isVideo: isVid
            ))
            if size > 0 {
                sizeCounts[size, default: 0] += 1
            }
        }

        let total = metas.count
        let throttle = ProgressThrottle(onProgress)
        throttle.emit(phase: "Indexing \(total) files", completed: 0, total: total, force: true)

        // Tier 1 fast-path: compute 4 KB head/tail slice digests only where exact byte sizes collide.
        var partialByID: [String: String] = [:]
        var partialCounts: [String: Int] = [:]
        for meta in metas where (sizeCounts[meta.byteSize] ?? 0) >= 2 {
            try Task.checkCancellation()
            if let p = try? ExactHasher.partialDigest(for: meta.url) {
                let key = "\(meta.byteSize):\(p)"
                partialByID[meta.id] = key
                partialCounts[key, default: 0] += 1
            }
        }

        let needVision = (algorithm == .visionFeaturePrint)
        let partialSnapshot = partialByID
        let partialCountsSnapshot = partialCounts

        // Pre-fetch cached entries sequentially from actor before parallel decode/hash pool.
        var cachedByIndex: [Int: CachedAssetRecord] = [:]
        if let cacheStore {
            for (idx, meta) in metas.enumerated() {
                if let hit = try? await cacheStore.lookup(
                    assetID: meta.id,
                    modificationTimestamp: meta.modDate.timeIntervalSince1970,
                    byteSize: meta.byteSize
                ) {
                    cachedByIndex[idx] = hit
                }
            }
        }
        let cachedSnapshot = cachedByIndex

        struct WorkerOutput: Sendable {
            let index: Int
            let record: ScannedItemRecord
            let upsert: CacheUpsertEntry?
            let wasCacheHit: Bool
        }

        let metasSnapshot = metas
        var orderedRecords = [ScannedItemRecord?](repeating: nil, count: total)
        var pendingUpserts: [CacheUpsertEntry] = []
        var cacheHits = 0
        var completed = 0
        let limit = Self.workerLimit

        try await withThrowingTaskGroup(of: WorkerOutput.self) { group in
            func enqueueLocal(_ idx: Int, _ meta: FileMeta, _ cached: CachedAssetRecord?) {
                let partialKey = partialSnapshot[meta.id]
                let needsFullSHA = (partialKey.flatMap { partialCountsSnapshot[$0] } ?? 0) >= 2
                group.addTask {
                    try Task.checkCancellation()
                    let modTS = meta.modDate.timeIntervalSince1970
                    var fullSHA = cached?.fullSHA256
                    let didComputeNewSHA: Bool
                    if needsFullSHA && fullSHA == nil {
                        fullSHA = try? ExactHasher.fullSHA256(for: meta.url)
                        didComputeNewSHA = (fullSHA != nil)
                    } else {
                        didComputeNewSHA = false
                    }

                    let sig: ImageSignature
                    var width = cached?.pixelWidth ?? 0
                    var height = cached?.pixelHeight ?? 0
                    var duration: TimeInterval = cached?.duration ?? 0
                    var wasHit = false
                    var needsUpsert = didComputeNewSHA

                    if let cachedSig = cached?.signature,
                       (!needVision || !cachedSig.visionPrints.isEmpty || meta.isVideo)
                    {
                        sig = cachedSig
                        wasHit = true
                        if !meta.isVideo && (width == 0 || height == 0) {
                            let dims = PerceptualHasher.readImageDimensions(at: meta.url)
                            width = dims.width
                            height = dims.height
                            needsUpsert = true
                        } else if meta.isVideo && (width == 0 || height == 0 || duration == 0) {
                            let v = await VideoKeyframeHasher.analyzeVideo(at: meta.url)
                            duration = v.duration
                            width = v.width
                            height = v.height
                            needsUpsert = true
                        }
                    } else if meta.isVideo {
                        let v = await VideoKeyframeHasher.analyzeVideo(at: meta.url)
                        sig = v.signature
                        duration = v.duration
                        width = v.width
                        height = v.height
                        needsUpsert = true
                    } else {
                        let info = PerceptualHasher.analyzeImageFile(at: meta.url, computeVisionPrint: needVision)
                        sig = info.signature
                        width = info.pixelWidth
                        height = info.pixelHeight
                        needsUpsert = true
                    }

                    let filename = meta.url.lastPathComponent
                    let candidate = CandidateAsset(
                        id: meta.id,
                        filename: filename,
                        pixelWidth: width,
                        pixelHeight: height,
                        byteSize: meta.byteSize,
                        duration: duration,
                        creationDate: meta.creationDate,
                        modificationDate: meta.modDate,
                        formatFidelity: MediaFormatFidelity.infer(filename: filename),
                        mediaKind: meta.isVideo ? .video : .photo,
                        isCorrupt: sig.isCorrupt,
                        localFileURL: meta.url
                    )
                    let rec = ScannedItemRecord(asset: candidate, exactSHA256: fullSHA, signature: sig)
                    let upsertEntry: CacheUpsertEntry? = needsUpsert ? CacheUpsertEntry(
                        assetID: meta.id,
                        modificationTimestamp: modTS,
                        byteSize: meta.byteSize,
                        pixelWidth: width,
                        pixelHeight: height,
                        duration: duration,
                        filename: filename,
                        partialSHA256: partialKey,
                        fullSHA256: fullSHA,
                        signature: sig
                    ) : nil

                    return WorkerOutput(index: idx, record: rec, upsert: upsertEntry, wasCacheHit: wasHit)
                }
            }

            var nextIndex = 0
            while nextIndex < min(limit, total) {
                enqueueLocal(nextIndex, metasSnapshot[nextIndex], cachedSnapshot[nextIndex])
                nextIndex += 1
            }

            while let out = try await group.next() {
                try Task.checkCancellation()
                orderedRecords[out.index] = out.record
                if out.wasCacheHit { cacheHits += 1 }
                if let u = out.upsert {
                    pendingUpserts.append(u)
                    if pendingUpserts.count >= 250 {
                        try? await cacheStore?.upsertBatch(pendingUpserts)
                        pendingUpserts.removeAll(keepingCapacity: true)
                    }
                }
                completed += 1
                throttle.emit(phase: "Scanning \(out.record.asset.filename)", completed: completed, total: total)

                if nextIndex < total {
                    enqueueLocal(nextIndex, metasSnapshot[nextIndex], cachedSnapshot[nextIndex])
                    nextIndex += 1
                }
            }
        }

        if !pendingUpserts.isEmpty {
            try? await cacheStore?.upsertBatch(pendingUpserts)
        }

        let records = orderedRecords.compactMap { $0 }
        let groups = Self.recluster(
            records: records,
            algorithm: algorithm,
            minSimilarityPercent: minSimilarityPercent,
            matchRotations: matchRotations,
            policy: policy
        )
        return ScanSession(records: records, groups: groups, scannedCount: metas.count, cacheHitCount: cacheHits)
    }

    // MARK: - Apple Photos Library Scan

    public func scanPhotosLibrary(
        algorithm: PerceptualAlgorithm,
        minSimilarityPercent: Int,
        matchRotations: Bool,
        allowICloudDownloads: Bool,
        protectedAlbumIDs: Set<String>,
        policy: KeepPolicy,
        onProgress: (@Sendable (ScanProgress) -> Void)? = nil
    ) async throws -> ScanSession {
        guard await stager.requestAccess() else {
            throw PhotoStagerError.unauthorized
        }

        let lockedAssetIDs = await stager.assetIDs(inAlbumsWithIDs: protectedAlbumIDs)

        let fetchOpts = PHFetchOptions()
        fetchOpts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let fetchResult = PHAsset.fetchAssets(with: fetchOpts)
        let throttle = ProgressThrottle(onProgress)
        throttle.emit(phase: "Fetching Apple Photos catalog", completed: 0, total: fetchResult.count, force: true)

        var phAssets: [SendablePHAsset] = []
        phAssets.reserveCapacity(fetchResult.count)
        fetchResult.enumerateObjects { asset, _, _ in
            if asset.mediaType == .image || asset.mediaType == .video {
                phAssets.append(SendablePHAsset(asset: asset))
            }
        }

        let total = phAssets.count
        let needVision = (algorithm == .visionFeaturePrint)

        // Pre-fetch SQLite cache records using only in-memory PHAsset identifiers and modification dates (zero XPC calls).
        var cachedByIndex: [Int: CachedAssetRecord] = [:]
        if let cacheStore {
            for (idx, wrapped) in phAssets.enumerated() {
                let a = wrapped.asset
                let modDate = a.modificationDate ?? a.creationDate ?? Date(timeIntervalSince1970: 0)
                if let hit = try? await cacheStore.lookup(
                    assetID: a.localIdentifier,
                    modificationTimestamp: modDate.timeIntervalSince1970
                ) {
                    cachedByIndex[idx] = hit
                }
            }
        }
        let cachedSnapshot = cachedByIndex

        struct PhotosWorkerOutput: Sendable {
            let index: Int
            let record: ScannedItemRecord
            let upsert: CacheUpsertEntry?
            let wasCacheHit: Bool
        }

        let phAssetsSnapshot = phAssets
        var orderedRecords = [ScannedItemRecord?](repeating: nil, count: total)
        var pendingUpserts: [CacheUpsertEntry] = []
        var cacheHits = 0
        var skippedICloudCount = 0
        var completed = 0
        let limit = Self.workerLimit

        try await withThrowingTaskGroup(of: PhotosWorkerOutput.self) { group in
            func enqueuePhoto(_ idx: Int, _ wrapped: SendablePHAsset, _ cached: CachedAssetRecord?, _ isLocked: Bool) {
                group.addTask {
                    try Task.checkCancellation()
                    let asset = wrapped.asset
                    let id = asset.localIdentifier
                    let modDate = asset.modificationDate ?? asset.creationDate ?? Date(timeIntervalSince1970: 0)
                    let modTS = modDate.timeIntervalSince1970

                    var filename = cached?.filename ?? ""
                    var uti = cached?.uti
                    let byteSize = cached?.byteSize ?? 0
                    let fullSHA = cached?.fullSHA256
                    var isLive = asset.mediaSubtypes.contains(.photoLive)
                    let sig: ImageSignature
                    var wasHit = false
                    var needsUpsert = false

                    if let cachedSig = cached?.signature,
                       !filename.isEmpty,
                       (!needVision || !cachedSig.visionPrints.isEmpty || asset.mediaType == .video)
                    {
                        sig = cachedSig
                        wasHit = true
                    } else {
                        // Fetch public PHAssetResource metadata only on cache miss (zero undocumented KVC).
                        let resources = PHAssetResource.assetResources(for: asset)
                        let primary = resources.first(where: { $0.type == .photo || $0.type == .video || $0.type == .fullSizePhoto }) ?? resources.first
                        filename = primary?.originalFilename ?? "Asset-\(id.prefix(8))"
                        uti = primary?.uniformTypeIdentifier
                        if resources.contains(where: { $0.type == .pairedVideo }) {
                            isLive = true
                        }

                        if let cachedSig = cached?.signature,
                           (!needVision || !cachedSig.visionPrints.isEmpty || asset.mediaType == .video)
                        {
                            sig = cachedSig
                            wasHit = true
                            needsUpsert = true
                        } else if asset.mediaType == .video {
                            sig = await Self.hashPhotosVideo(asset, allowNetworkAccess: allowICloudDownloads)
                            needsUpsert = !sig.isCorrupt && !sig.isSkippedICloud
                        } else {
                            sig = await Self.hashPhotosImage(asset, allowNetworkAccess: allowICloudDownloads, computeVision: needVision)
                            needsUpsert = !sig.isCorrupt && !sig.isSkippedICloud
                        }
                    }

                    let mediaKind: AssetMediaKind
                    if asset.mediaType == .video {
                        mediaKind = .video
                    } else if isLive {
                        mediaKind = .livePhoto
                    } else {
                        mediaKind = .photo
                    }

                    let candidate = CandidateAsset(
                        id: id,
                        filename: filename,
                        pixelWidth: asset.pixelWidth,
                        pixelHeight: asset.pixelHeight,
                        byteSize: byteSize,
                        duration: asset.duration,
                        creationDate: asset.creationDate,
                        modificationDate: modDate,
                        formatFidelity: MediaFormatFidelity.infer(filename: filename, utiIdentifier: uti),
                        mediaKind: mediaKind,
                        isFavorite: asset.isFavorite,
                        inProtectedAlbum: isLocked,
                        hasLocation: asset.location != nil,
                        isCorrupt: sig.isCorrupt
                    )

                    let rec = ScannedItemRecord(asset: candidate, exactSHA256: fullSHA, signature: sig)
                    let upsertEntry: CacheUpsertEntry? = needsUpsert ? CacheUpsertEntry(
                        assetID: id,
                        modificationTimestamp: modTS,
                        byteSize: byteSize,
                        pixelWidth: asset.pixelWidth,
                        pixelHeight: asset.pixelHeight,
                        duration: asset.duration,
                        filename: filename,
                        uti: uti,
                        partialSHA256: nil,
                        fullSHA256: fullSHA,
                        signature: sig
                    ) : nil

                    return PhotosWorkerOutput(index: idx, record: rec, upsert: upsertEntry, wasCacheHit: wasHit)
                }
            }

            var nextIndex = 0
            while nextIndex < min(limit, total) {
                let w = phAssetsSnapshot[nextIndex]
                enqueuePhoto(nextIndex, w, cachedSnapshot[nextIndex], lockedAssetIDs.contains(w.asset.localIdentifier))
                nextIndex += 1
            }

            while let out = try await group.next() {
                try Task.checkCancellation()
                orderedRecords[out.index] = out.record
                if out.wasCacheHit { cacheHits += 1 }
                if out.record.signature.isSkippedICloud { skippedICloudCount += 1 }
                if let u = out.upsert {
                    pendingUpserts.append(u)
                    if pendingUpserts.count >= 250 {
                        try? await cacheStore?.upsertBatch(pendingUpserts)
                        pendingUpserts.removeAll(keepingCapacity: true)
                    }
                }
                completed += 1
                throttle.emit(phase: "Scanning \(out.record.asset.filename)", completed: completed, total: total)

                if nextIndex < total {
                    let w = phAssetsSnapshot[nextIndex]
                    enqueuePhoto(nextIndex, w, cachedSnapshot[nextIndex], lockedAssetIDs.contains(w.asset.localIdentifier))
                    nextIndex += 1
                }
            }
        }

        var records = orderedRecords.compactMap { $0 }

        // Stream public PHAssetResource data ONLY for candidate duplicate members missing exact byteSize / SHA-256.
        let broadGroups = Self.recluster(
            records: records,
            algorithm: algorithm,
            minSimilarityPercent: min(minSimilarityPercent, 96),
            matchRotations: matchRotations,
            policy: policy,
            protectedAlbumAssetIDs: lockedAssetIDs
        )
        let candidateIDs = Set(broadGroups.flatMap { $0.assets.map(\.id) })
        let assetByID = Dictionary(uniqueKeysWithValues: phAssets.map { ($0.asset.localIdentifier, $0) })

        let enrichIndices = records.enumerated().compactMap { idx, rec -> Int? in
            guard candidateIDs.contains(rec.asset.id),
                  (rec.asset.byteSize == 0 || rec.exactSHA256 == nil)
            else { return nil }
            return idx
        }

        if !enrichIndices.isEmpty {
            throttle.emit(phase: "Verifying exact SHA-256 and byte sizes…", completed: 0, total: enrichIndices.count, force: true)
            var verifiedDone = 0
            try await withThrowingTaskGroup(of: (Int, Int64, String?).self) { group in
                var cursor = 0
                while cursor < min(limit, enrichIndices.count) {
                    let recIdx = enrichIndices[cursor]
                    cursor += 1
                    if let wrapped = assetByID[records[recIdx].asset.id] {
                        group.addTask {
                            try Task.checkCancellation()
                            let res = await Self.streamPrimaryResourceDigestAndSize(
                                for: wrapped.asset,
                                allowNetworkAccess: allowICloudDownloads
                            )
                            return (recIdx, res.byteSize, res.sha256)
                        }
                    }
                }

                while let (recIdx, exactBytes, sha) = try await group.next() {
                    try Task.checkCancellation()
                    verifiedDone += 1
                    let old = records[recIdx]
                    let finalBytes = exactBytes > 0 ? exactBytes : old.asset.byteSize
                    let finalSHA = sha ?? old.exactSHA256
                    if finalBytes != old.asset.byteSize || finalSHA != old.exactSHA256 {
                        let updatedAsset = CandidateAsset(
                            id: old.asset.id,
                            filename: old.asset.filename,
                            pixelWidth: old.asset.pixelWidth,
                            pixelHeight: old.asset.pixelHeight,
                            byteSize: finalBytes,
                            duration: old.asset.duration,
                            creationDate: old.asset.creationDate,
                            modificationDate: old.asset.modificationDate,
                            formatFidelity: old.asset.formatFidelity,
                            mediaKind: old.asset.mediaKind,
                            isFavorite: old.asset.isFavorite,
                            inProtectedAlbum: old.asset.inProtectedAlbum,
                            hasLocation: old.asset.hasLocation,
                            isCorrupt: old.asset.isCorrupt
                        )
                        records[recIdx] = ScannedItemRecord(asset: updatedAsset, exactSHA256: finalSHA, signature: old.signature)
                        let modTS = (updatedAsset.modificationDate ?? updatedAsset.creationDate ?? Date(timeIntervalSince1970: 0)).timeIntervalSince1970
                        pendingUpserts.append(CacheUpsertEntry(
                            assetID: updatedAsset.id,
                            modificationTimestamp: modTS,
                            byteSize: finalBytes,
                            pixelWidth: updatedAsset.pixelWidth,
                            pixelHeight: updatedAsset.pixelHeight,
                            duration: updatedAsset.duration,
                            filename: updatedAsset.filename,
                            partialSHA256: nil,
                            fullSHA256: finalSHA,
                            signature: old.signature
                        ))
                    }
                    throttle.emit(phase: "Verifying \(old.asset.filename)", completed: verifiedDone, total: enrichIndices.count)

                    if cursor < enrichIndices.count {
                        let nextRecIdx = enrichIndices[cursor]
                        cursor += 1
                        if let wrapped = assetByID[records[nextRecIdx].asset.id] {
                            group.addTask {
                                try Task.checkCancellation()
                                let res = await Self.streamPrimaryResourceDigestAndSize(
                                    for: wrapped.asset,
                                    allowNetworkAccess: allowICloudDownloads
                                )
                                return (nextRecIdx, res.byteSize, res.sha256)
                            }
                        }
                    }
                }
            }
        }

        if !pendingUpserts.isEmpty {
            try? await cacheStore?.upsertBatch(pendingUpserts)
        }

        let groups = Self.recluster(
            records: records,
            algorithm: algorithm,
            minSimilarityPercent: minSimilarityPercent,
            matchRotations: matchRotations,
            policy: policy,
            protectedAlbumAssetIDs: lockedAssetIDs
        )
        return ScanSession(
            records: records,
            groups: groups,
            scannedCount: total,
            cacheHitCount: cacheHits,
            skippedICloudCount: skippedICloudCount
        )
    }

    // MARK: - PhotoKit Async Helpers (Public SDK Only)

    private static func streamPrimaryResourceDigestAndSize(
        for asset: PHAsset,
        allowNetworkAccess: Bool
    ) async -> (byteSize: Int64, sha256: String?) {
        let resources = PHAssetResource.assetResources(for: asset)
        guard let primary = resources.first(where: { $0.type == .photo || $0.type == .video || $0.type == .fullSizePhoto }) ?? resources.first else {
            return (0, nil)
        }
        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = allowNetworkAccess

        return await withCheckedContinuation { continuation in
            final class HasherBox: @unchecked Sendable {
                var hasher = SHA256()
                var byteCount: Int64 = 0
                var resumed = false
            }
            let box = HasherBox()
            PHAssetResourceManager.default().requestData(
                for: primary,
                options: opts,
                dataReceivedHandler: { chunk in
                    box.byteCount += Int64(chunk.count)
                    box.hasher.update(data: chunk)
                },
                completionHandler: { error in
                    guard !box.resumed else { return }
                    box.resumed = true
                    if error != nil || box.byteCount == 0 {
                        continuation.resume(returning: (0, nil))
                    } else {
                        let hex = box.hasher.finalize().map { String(format: "%02x", $0) }.joined()
                        continuation.resume(returning: (box.byteCount, hex))
                    }
                }
            )
        }
    }

    private static func requestPhotoKitCGImage(
        _ asset: PHAsset,
        allowNetworkAccess: Bool
    ) async -> (cgImage: CGImage?, isInCloudSkipped: Bool) {
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .exact
        opts.isNetworkAccessAllowed = allowNetworkAccess
        opts.isSynchronous = false

        return await withCheckedContinuation { continuation in
            final class ResumeGuard: @unchecked Sendable { var done = false }
            let guardBox = ResumeGuard()
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 512, height: 512),
                contentMode: .aspectFit,
                options: opts
            ) { nsImage, info in
                let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                guard !isDegraded, !guardBox.done else { return }
                guardBox.done = true
                let cg = nsImage?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                if let cg {
                    continuation.resume(returning: (cg, false))
                } else {
                    let inCloud = (info?[PHImageResultIsInCloudKey] as? Bool) ?? false
                    let cancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
                    let hasNetBlocked = !allowNetworkAccess && (inCloud || info?[PHImageErrorKey] != nil)
                    continuation.resume(returning: (nil, inCloud || cancelled || hasNetBlocked))
                }
            }
        }
    }

    private static func hashPhotosImage(
        _ asset: PHAsset,
        allowNetworkAccess: Bool,
        computeVision: Bool
    ) async -> ImageSignature {
        let fetched = await requestPhotoKitCGImage(asset, allowNetworkAccess: allowNetworkAccess)
        guard let cgImage = fetched.cgImage else {
            return fetched.isInCloudSkipped ? .skippedICloud : .corrupt
        }
        return PerceptualHasher.analyzeCGImage(cgImage, computeVisionPrint: computeVision)
    }

    private static func hashPhotosVideo(
        _ asset: PHAsset,
        allowNetworkAccess: Bool
    ) async -> ImageSignature {
        let opts = PHVideoRequestOptions()
        opts.deliveryMode = .mediumQualityFormat
        opts.isNetworkAccessAllowed = allowNetworkAccess

        return await withCheckedContinuation { continuation in
            final class ResumeGuard: @unchecked Sendable { var done = false }
            let guardBox = ResumeGuard()
            PHImageManager.default().requestAVAsset(forVideo: asset, options: opts) { avAsset, _, info in
                guard !guardBox.done else { return }
                guardBox.done = true
                guard let avAsset else {
                    let inCloud = (info?[PHImageResultIsInCloudKey] as? Bool) ?? false
                    let cancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
                    let isCloudSkip = inCloud || cancelled || (!allowNetworkAccess && info?[PHImageErrorKey] != nil)
                    continuation.resume(returning: isCloudSkip ? .skippedICloud : .corrupt)
                    return
                }
                if let urlAsset = avAsset as? AVURLAsset {
                    let url = urlAsset.url
                    Task {
                        let sig = await VideoKeyframeHasher.analyzeVideo(at: url).signature
                        continuation.resume(returning: sig)
                    }
                } else {
                    // Safety invariant: PhotoKit hands off an immutable AVComposition snapshot once to resultHandler.
                    final class AssetTransfer: @unchecked Sendable {
                        let asset: AVAsset
                        init(_ asset: AVAsset) { self.asset = asset }
                    }
                    let transfer = AssetTransfer(avAsset)
                    Task {
                        let sig = await VideoKeyframeHasher.analyzeAVAsset(transfer.asset).signature
                        continuation.resume(returning: sig)
                    }
                }
            }
        }
    }
}
