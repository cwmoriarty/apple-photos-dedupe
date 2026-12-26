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
        protectedAlbumAssetIDs: Set<String>? = nil,
        isCancelled: (@Sendable () -> Bool)? = nil
    ) -> [DuplicateGroup] {
        if isCancelled?() == true { return [] }
        let usableRecords = records.filter { !$0.signature.isSkippedICloud }
        guard usableRecords.count >= 2 else { return [] }

        let enrichedRecords: [ScannedItemRecord] = usableRecords.map { rec in
            let shouldLock = protectedAlbumAssetIDs.map { $0.contains(rec.asset.id) } ?? rec.asset.inProtectedAlbum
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
        var tierByRoot = Array(repeating: MatchTier.exactSHA256, count: enrichedRecords.count)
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
            matchRotations: matchRotations,
            isCancelled: isCancelled
        )
        if isCancelled?() == true { return [] }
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

        // 3. Tier 3: Duration-sorted sliding-window video keyframe star-pivot medoid clustering.
        let videoItems: [(id: String, duration: TimeInterval, sig: ImageSignature)] = enrichedRecords.compactMap { rec in
            guard rec.asset.mediaKind == .video, !rec.signature.isCorrupt else { return nil }
            return (rec.asset.id, rec.asset.duration, rec.signature)
        }
        let videoClusters = BKTreeClusterer.clusterVideos(
            items: videoItems,
            minSimilarityPercent: minSimilarityPercent,
            matchRotations: matchRotations,
            isCancelled: isCancelled
        )
        if isCancelled?() == true { return [] }
        for cluster in videoClusters {
            let indices = cluster.memberIDs.compactMap { indexByID[$0] }
            guard let first = indices.first else { continue }
            let shas = Set(indices.compactMap { enrichedRecords[$0].exactSHA256 })
            let allExact = shas.count == 1 && indices.allSatisfy { enrichedRecords[$0].exactSHA256 != nil }
            let tier: MatchTier = allExact ? .exactSHA256 : .videoKeyframes
            let sim = allExact ? 100 : cluster.similarityPercent
            for idx in indices.dropFirst() {
                unite(first, idx, tier: tier, sim: sim)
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
        let fetchedImg = await requestPhotoKitCGImage(phAsset, allowNetworkAccess: allowNetworkAccess, computeVision: true)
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

        // Bulk-load cached entries before Tier 1 partial digests so warm folder scans reuse cached partial SHA-256 slices.
        var allCached: [String: CachedAssetRecord] = [:]
        if let cacheStore, let loaded = try? await cacheStore.loadAll() {
            allCached = loaded
        }

        // Tier 1 fast-path: compute 4 KB head/tail slice digests only where exact byte sizes collide.
        var partialByID: [String: String] = [:]
        var partialCounts: [String: Int] = [:]
        for meta in metas where (sizeCounts[meta.byteSize] ?? 0) >= 2 {
            try Task.checkCancellation()
            if let hit = allCached[meta.id],
               abs(hit.modificationTimestamp - meta.modDate.timeIntervalSince1970) < 0.001,
               (meta.byteSize == 0 || hit.byteSize == 0 || hit.byteSize == meta.byteSize),
               let cachedPartial = hit.partialSHA256, !cachedPartial.isEmpty
            {
                let key = cachedPartial.contains(":") ? cachedPartial : "\(meta.byteSize):\(cachedPartial)"
                partialByID[meta.id] = key
                partialCounts[key, default: 0] += 1
            } else if let p = try? ExactHasher.partialDigest(for: meta.url) {
                let key = "\(meta.byteSize):\(p)"
                partialByID[meta.id] = key
                partialCounts[key, default: 0] += 1
            }
        }

        let needVision = (algorithm == .visionFeaturePrint)
        let partialSnapshot = partialByID
        let partialCountsSnapshot = partialCounts

        struct LocalMiss: Sendable {
            let index: Int
            let meta: FileMeta
            let cached: CachedAssetRecord?
            let partialKey: String?
            let needsFullSHA: Bool
        }

        var orderedRecords = [ScannedItemRecord?](repeating: nil, count: total)
        var misses: [LocalMiss] = []
        var cacheHits = 0
        var completed = 0

        for (idx, meta) in metas.enumerated() {
            try Task.checkCancellation()
            let validCached: CachedAssetRecord?
            if let hit = allCached[meta.id],
               abs(hit.modificationTimestamp - meta.modDate.timeIntervalSince1970) < 0.001,
               (meta.byteSize == 0 || hit.byteSize == 0 || hit.byteSize == meta.byteSize)
            {
                validCached = hit
            } else {
                validCached = nil
            }

            let partialKey = partialSnapshot[meta.id]
            let needsFullSHA = (partialKey.flatMap { partialCountsSnapshot[$0] } ?? 0) >= 2

            // Resolve complete warm cache hits synchronously without spawning a Swift Task.
            if let cached = validCached,
               let cachedSig = cached.signature,
               (!needVision || !cachedSig.visionPrints.isEmpty || meta.isVideo),
               (!needsFullSHA || cached.fullSHA256 != nil),
               cached.pixelWidth > 0, cached.pixelHeight > 0,
               (!meta.isVideo || cached.duration > 0)
            {
                let filename = meta.url.lastPathComponent
                let candidate = CandidateAsset(
                    id: meta.id,
                    filename: filename,
                    pixelWidth: cached.pixelWidth,
                    pixelHeight: cached.pixelHeight,
                    byteSize: meta.byteSize,
                    duration: cached.duration,
                    creationDate: meta.creationDate,
                    modificationDate: meta.modDate,
                    formatFidelity: MediaFormatFidelity.infer(filename: filename),
                    mediaKind: meta.isVideo ? .video : .photo,
                    isCorrupt: cachedSig.isCorrupt,
                    localFileURL: meta.url
                )
                orderedRecords[idx] = ScannedItemRecord(asset: candidate, exactSHA256: cached.fullSHA256, signature: cachedSig)
                cacheHits += 1
                completed += 1
            } else {
                misses.append(LocalMiss(index: idx, meta: meta, cached: validCached, partialKey: partialKey, needsFullSHA: needsFullSHA))
            }
        }
        allCached.removeAll(keepingCapacity: false)

        if cacheHits > 0 {
            throttle.emit(phase: "Loaded \(cacheHits) cached items", completed: completed, total: total, force: true)
        }

        struct WorkerOutput: Sendable {
            let index: Int
            let record: ScannedItemRecord
            let upsert: CacheUpsertEntry?
            let wasCacheHit: Bool
        }

        var pendingUpserts: [CacheUpsertEntry] = []
        let limit = Self.workerLimit

        if !misses.isEmpty {
            let missesSnapshot = misses
            let missCount = missesSnapshot.count
            try await withThrowingTaskGroup(of: WorkerOutput.self) { group in
                func enqueueLocal(_ miss: LocalMiss) {
                    let meta = miss.meta
                    let cached = miss.cached
                    let partialKey = miss.partialKey
                    let needsFullSHA = miss.needsFullSHA
                    let idx = miss.index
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

                var nextMiss = 0
                while nextMiss < min(limit, missCount) {
                    enqueueLocal(missesSnapshot[nextMiss])
                    nextMiss += 1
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

                    if nextMiss < missCount {
                        enqueueLocal(missesSnapshot[nextMiss])
                        nextMiss += 1
                    }
                }
            }
        }

        if !pendingUpserts.isEmpty {
            try? await cacheStore?.upsertBatch(pendingUpserts)
        }

        let records = orderedRecords.compactMap { $0 }
        throttle.emit(phase: "Clustering \(records.count) items…", completed: total, total: total, force: true)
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
        let rawCount = fetchResult.count
        let needVision = (algorithm == .visionFeaturePrint)
        let throttle = ProgressThrottle(onProgress)

        // Bulk-load SQLite cache records in a single SQLite scan before streaming PHFetchResult.
        throttle.emit(phase: "Loading local hash cache…", completed: 0, total: rawCount, force: true)
        var allCached: [String: CachedAssetRecord] = [:]
        if let cacheStore, let loaded = try? await cacheStore.loadAll() {
            allCached = loaded
        }

        struct PhotoMiss: Sendable {
            let recordIndex: Int
            let fetchIndex: Int
            let cached: CachedAssetRecord?
            let isLocked: Bool
        }

        // Stream PHFetchResult in autoreleasepool batches so 500k+ PHAsset Obj-C objects are never
        // materialized simultaneously, and resolve complete warm cache hits synchronously with zero Tasks.
        var orderedRecords: [ScannedItemRecord?] = []
        orderedRecords.reserveCapacity(rawCount)
        var misses: [PhotoMiss] = []
        var cacheHits = 0
        var skippedICloudCount = 0

        let batchSize = 1_000
        var fetchCursor = 0
        while fetchCursor < rawCount {
            try Task.checkCancellation()
            let batchEnd = min(rawCount, fetchCursor + batchSize)
            autoreleasepool {
                var idx = fetchCursor
                while idx < batchEnd {
                    let asset = fetchResult.object(at: idx)
                    if asset.mediaType == .image || asset.mediaType == .video {
                        let recordIdx = orderedRecords.count
                        let id = asset.localIdentifier
                        let modDate = asset.modificationDate ?? asset.creationDate ?? Date(timeIntervalSince1970: 0)
                        let modTS = modDate.timeIntervalSince1970
                        let isLocked = lockedAssetIDs.contains(id)

                        let validCached: CachedAssetRecord?
                        if let hit = allCached[id], abs(hit.modificationTimestamp - modTS) < 0.001 {
                            validCached = hit
                        } else {
                            validCached = nil
                        }

                        if let cached = validCached,
                           let cachedSig = cached.signature,
                           let cachedFilename = cached.filename,
                           !cachedFilename.isEmpty,
                           (!needVision || !cachedSig.visionPrints.isEmpty || asset.mediaType == .video)
                        {
                            let isLive = asset.mediaSubtypes.contains(.photoLive)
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
                                filename: cachedFilename,
                                pixelWidth: asset.pixelWidth,
                                pixelHeight: asset.pixelHeight,
                                byteSize: cached.byteSize,
                                duration: asset.duration,
                                creationDate: asset.creationDate,
                                modificationDate: modDate,
                                formatFidelity: MediaFormatFidelity.infer(filename: cachedFilename, utiIdentifier: cached.uti),
                                mediaKind: mediaKind,
                                isFavorite: asset.isFavorite,
                                inProtectedAlbum: isLocked,
                                hasLocation: asset.location != nil,
                                isCorrupt: cachedSig.isCorrupt
                            )
                            orderedRecords.append(ScannedItemRecord(asset: candidate, exactSHA256: cached.fullSHA256, signature: cachedSig))
                            cacheHits += 1
                            if cachedSig.isSkippedICloud { skippedICloudCount += 1 }
                        } else {
                            orderedRecords.append(nil)
                            misses.append(PhotoMiss(recordIndex: recordIdx, fetchIndex: idx, cached: validCached, isLocked: isLocked))
                        }
                    }
                    idx += 1
                }
            }
            fetchCursor = batchEnd
            throttle.emit(phase: "Checking cache (\(cacheHits) hits)…", completed: fetchCursor, total: rawCount)
        }
        // Release full cache dictionary immediately before worker decode tasks begin.
        allCached.removeAll(keepingCapacity: false)

        let total = orderedRecords.count
        var completed = cacheHits
        if cacheHits > 0 {
            throttle.emit(phase: "Loaded \(cacheHits) cached items", completed: completed, total: total, force: true)
        }

        struct PhotosWorkerOutput: Sendable {
            let index: Int
            let record: ScannedItemRecord
            let upsert: CacheUpsertEntry?
            let wasCacheHit: Bool
        }

        var pendingUpserts: [CacheUpsertEntry] = []
        let limit = Self.workerLimit

        if !misses.isEmpty {
            let missesSnapshot = misses
            let missCount = missesSnapshot.count
            try await withThrowingTaskGroup(of: PhotosWorkerOutput.self) { group in
                func enqueuePhoto(_ miss: PhotoMiss) {
                    let wrapped = autoreleasepool {
                        SendablePHAsset(asset: fetchResult.object(at: miss.fetchIndex))
                    }
                    let idx = miss.recordIndex
                    let cached = miss.cached
                    let isLocked = miss.isLocked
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

                var nextMiss = 0
                while nextMiss < min(limit, missCount) {
                    enqueuePhoto(missesSnapshot[nextMiss])
                    nextMiss += 1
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

                    if nextMiss < missCount {
                        enqueuePhoto(missesSnapshot[nextMiss])
                        nextMiss += 1
                    }
                }
            }
        }

        if !pendingUpserts.isEmpty {
            try? await cacheStore?.upsertBatch(pendingUpserts)
            pendingUpserts.removeAll()
        }

        let records = orderedRecords.compactMap { $0 }
        try Task.checkCancellation()

        // Cluster once using fast Pigeonhole Multi-Index Hashing and return results immediately.
        // Exact byte-size / SHA-256 verification on Apple Photos groups is fetched lazily on group selection
        // so 400k-item scans never block for minutes streaming full-res assets at the end of a scan.
        throttle.emit(phase: "Clustering \(records.count) items…", completed: total, total: total, force: true)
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

    /// Lazily streams public PHAssetResource bytes for a small inspected group to populate exact byteSize and SHA-256.
    public func enrichPhotoKitGroupResources(
        records: [ScannedItemRecord],
        allowICloudDownloads: Bool
    ) async -> [String: (byteSize: Int64, sha256: String?)] {
        let missing = records.filter {
            $0.asset.localFileURL == nil && ($0.asset.byteSize == 0 || $0.exactSHA256 == nil)
        }
        guard !missing.isEmpty else { return [:] }

        let ids = missing.map(\.asset.id)
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var assetsByID: [String: SendablePHAsset] = [:]
        fetched.enumerateObjects { asset, _, _ in
            assetsByID[asset.localIdentifier] = SendablePHAsset(asset: asset)
        }

        var results: [String: (byteSize: Int64, sha256: String?)] = [:]
        var upserts: [CacheUpsertEntry] = []

        for rec in missing {
            if Task.isCancelled { break }
            guard let wrapped = assetsByID[rec.asset.id] else { continue }
            // Avoid stalling interactive group inspection on multi-hundred-MB videos unless already local/small.
            let res = await Self.streamPrimaryResourceDigestAndSize(
                for: wrapped.asset,
                allowNetworkAccess: allowICloudDownloads
            )
            if res.byteSize > 0 || res.sha256 != nil {
                results[rec.asset.id] = res
                let modTS = (rec.asset.modificationDate ?? rec.asset.creationDate ?? Date(timeIntervalSince1970: 0)).timeIntervalSince1970
                upserts.append(CacheUpsertEntry(
                    assetID: rec.asset.id,
                    modificationTimestamp: modTS,
                    byteSize: res.byteSize,
                    pixelWidth: rec.asset.pixelWidth,
                    pixelHeight: rec.asset.pixelHeight,
                    duration: rec.asset.duration,
                    filename: rec.asset.filename,
                    partialSHA256: nil,
                    fullSHA256: res.sha256,
                    signature: rec.signature
                ))
            }
        }
        if !upserts.isEmpty {
            try? await cacheStore?.upsertBatch(upserts)
        }
        return results
    }

    // MARK: - PhotoKit Async Helpers (Public SDK Only)

    public enum PhotoKitCallbackDisposition: Equatable, Sendable {
        case waitForHighQuality
        case useImage
        case skipICloud
        case failCorrupt
    }

    /// Evaluates a PhotoKit `requestImage` callback so terminal degraded callbacks (e.g. iCloud-only assets when
    /// `allowNetworkAccess == false`, cancellations, or errors) never leave a `CheckedContinuation` unresumed.
    public nonisolated static func evaluatePhotoKitImageCallback(
        hasImage: Bool,
        imageWidth: Int,
        imageHeight: Int,
        isDegraded: Bool,
        isCancelled: Bool,
        hasError: Bool,
        isInCloud: Bool,
        allowNetworkAccess: Bool,
        minPreviewDimension: Int = 128
    ) -> PhotoKitCallbackDisposition {
        if isCancelled {
            return .skipICloud
        }
        if !isDegraded {
            if hasImage {
                return .useImage
            }
            let cloudBlocked = isInCloud || (!allowNetworkAccess && hasError)
            return cloudBlocked ? .skipICloud : .failCorrupt
        }
        let isTerminalDegraded = (isInCloud && !allowNetworkAccess) || hasError || !hasImage
        if isTerminalDegraded {
            if hasImage && max(imageWidth, imageHeight) >= minPreviewDimension {
                return .useImage
            }
            let cloudBlocked = isInCloud || !allowNetworkAccess
            return cloudBlocked ? .skipICloud : .failCorrupt
        }
        return .waitForHighQuality
    }

    private final class ResourceStreamGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<(byteSize: Int64, sha256: String?), Never>?
        private var requestID: PHAssetResourceDataRequestID = PHInvalidAssetResourceDataRequestID
        private var hasher = SHA256()
        private var byteCount: Int64 = 0
        private var cancelled = false

        func attach(_ cont: CheckedContinuation<(byteSize: Int64, sha256: String?), Never>) {
            lock.lock()
            let alreadyCancelled = cancelled
            if !alreadyCancelled {
                continuation = cont
            }
            lock.unlock()
            if alreadyCancelled {
                cont.resume(returning: (0, nil))
            }
        }

        func setRequestID(_ id: PHAssetResourceDataRequestID) {
            var shouldCancel = false
            lock.lock()
            requestID = id
            shouldCancel = cancelled && id != PHInvalidAssetResourceDataRequestID
            lock.unlock()
            if shouldCancel {
                PHAssetResourceManager.default().cancelDataRequest(id)
            }
        }

        func append(_ chunk: Data) {
            lock.lock()
            if continuation != nil {
                byteCount += Int64(chunk.count)
                hasher.update(data: chunk)
            }
            lock.unlock()
        }

        func complete(error: Error?) {
            var cont: CheckedContinuation<(byteSize: Int64, sha256: String?), Never>?
            var result: (Int64, String?) = (0, nil)
            lock.lock()
            cont = continuation
            continuation = nil
            if cont != nil, error == nil, byteCount > 0 {
                let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                result = (byteCount, hex)
            }
            lock.unlock()
            cont?.resume(returning: result)
        }

        func cancel() {
            var cont: CheckedContinuation<(byteSize: Int64, sha256: String?), Never>?
            var reqID: PHAssetResourceDataRequestID = PHInvalidAssetResourceDataRequestID
            lock.lock()
            cancelled = true
            cont = continuation
            continuation = nil
            reqID = requestID
            lock.unlock()
            if reqID != PHInvalidAssetResourceDataRequestID {
                PHAssetResourceManager.default().cancelDataRequest(reqID)
            }
            cont?.resume(returning: (0, nil))
        }
    }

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

        let gate = ResourceStreamGate()
        let timeoutSeconds: Int = allowNetworkAccess ? 90 : 30
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            gate.cancel()
        }
        defer { watchdog.cancel() }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.attach(continuation)
                let reqID = PHAssetResourceManager.default().requestData(
                    for: primary,
                    options: opts,
                    dataReceivedHandler: { chunk in
                        gate.append(chunk)
                    },
                    completionHandler: { error in
                        gate.complete(error: error)
                    }
                )
                gate.setRequestID(reqID)
            }
        } onCancel: {
            gate.cancel()
        }
    }

    private final class ImageRequestGate: @unchecked Sendable {
        private let lock = NSLock()
        private let minPreviewDimension: Int
        private var continuation: CheckedContinuation<(cgImage: CGImage?, isInCloudSkipped: Bool), Never>?
        private var requestID: PHImageRequestID = PHInvalidImageRequestID
        private var fallbackImage: CGImage?
        private var cancelled = false

        init(minPreviewDimension: Int = 128) {
            self.minPreviewDimension = minPreviewDimension
        }

        func attach(_ cont: CheckedContinuation<(cgImage: CGImage?, isInCloudSkipped: Bool), Never>) {
            lock.lock()
            let alreadyCancelled = cancelled
            if !alreadyCancelled {
                continuation = cont
            }
            lock.unlock()
            if alreadyCancelled {
                cont.resume(returning: (nil, true))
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

        func storeFallback(_ image: CGImage?) {
            guard let image else { return }
            lock.lock()
            if continuation != nil {
                fallbackImage = image
            }
            lock.unlock()
        }

        func finish(_ result: (cgImage: CGImage?, isInCloudSkipped: Bool)) {
            var cont: CheckedContinuation<(cgImage: CGImage?, isInCloudSkipped: Bool), Never>?
            lock.lock()
            cont = continuation
            continuation = nil
            fallbackImage = nil
            lock.unlock()
            cont?.resume(returning: result)
        }

        func cancelOrTimeout(useFallbackIfLargeEnough: Bool) {
            var cont: CheckedContinuation<(cgImage: CGImage?, isInCloudSkipped: Bool), Never>?
            var reqID: PHImageRequestID = PHInvalidImageRequestID
            var fb: CGImage?
            lock.lock()
            if !useFallbackIfLargeEnough {
                cancelled = true
            }
            cont = continuation
            continuation = nil
            reqID = requestID
            fb = fallbackImage
            fallbackImage = nil
            lock.unlock()

            if reqID != PHInvalidImageRequestID {
                PHImageManager.default().cancelImageRequest(reqID)
            }
            if let cont {
                if useFallbackIfLargeEnough, let fb, max(fb.width, fb.height) >= minPreviewDimension {
                    cont.resume(returning: (fb, false))
                } else {
                    cont.resume(returning: (nil, true))
                }
            }
        }
    }

    private static func requestPhotoKitCGImage(
        _ asset: PHAsset,
        allowNetworkAccess: Bool,
        computeVision: Bool = false
    ) async -> (cgImage: CGImage?, isInCloudSkipped: Bool) {
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .fast
        opts.isNetworkAccessAllowed = allowNetworkAccess
        opts.isSynchronous = false

        let targetDim: CGFloat = computeVision ? 512 : 256
        let minPreviewDim = computeVision ? 192 : 128
        let gate = ImageRequestGate(minPreviewDimension: minPreviewDim)
        let timeoutSeconds: Int = allowNetworkAccess ? 60 : 15
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            gate.cancelOrTimeout(useFallbackIfLargeEnough: true)
        }
        defer { watchdog.cancel() }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.attach(continuation)
                let reqID = PHImageManager.default().requestImage(
                    for: asset,
                    targetSize: CGSize(width: targetDim, height: targetDim),
                    contentMode: .aspectFit,
                    options: opts
                ) { nsImage, info in
                    let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                    let isCancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
                    let hasError = info?[PHImageErrorKey] != nil
                    let inCloud = (info?[PHImageResultIsInCloudKey] as? Bool) ?? false
                    let cg = nsImage?.cgImage(forProposedRect: nil, context: nil, hints: nil)

                    let disposition = Self.evaluatePhotoKitImageCallback(
                        hasImage: cg != nil,
                        imageWidth: cg?.width ?? 0,
                        imageHeight: cg?.height ?? 0,
                        isDegraded: isDegraded,
                        isCancelled: isCancelled,
                        hasError: hasError,
                        isInCloud: inCloud,
                        allowNetworkAccess: allowNetworkAccess,
                        minPreviewDimension: minPreviewDim
                    )

                    switch disposition {
                    case .waitForHighQuality:
                        gate.storeFallback(cg)
                    case .useImage:
                        if let cg {
                            gate.finish((cg, false))
                        } else {
                            gate.finish((nil, inCloud || isCancelled || !allowNetworkAccess))
                        }
                    case .skipICloud:
                        gate.finish((nil, true))
                    case .failCorrupt:
                        gate.finish((nil, false))
                    }
                }
                gate.setRequestID(reqID)
            }
        } onCancel: {
            gate.cancelOrTimeout(useFallbackIfLargeEnough: false)
        }
    }

    private static func hashPhotosImage(
        _ asset: PHAsset,
        allowNetworkAccess: Bool,
        computeVision: Bool
    ) async -> ImageSignature {
        let fetched = await requestPhotoKitCGImage(asset, allowNetworkAccess: allowNetworkAccess, computeVision: computeVision)
        guard let cgImage = fetched.cgImage else {
            return fetched.isInCloudSkipped ? .skippedICloud : .corrupt
        }
        return PerceptualHasher.analyzeCGImage(cgImage, computeVisionPrint: computeVision)
    }

    /// Safety invariant: PhotoKit hands off an immutable AVAsset snapshot once to resultHandler.
    private final class AVAssetTransfer: @unchecked Sendable {
        let asset: AVAsset
        init(_ asset: AVAsset) { self.asset = asset }
    }

    private enum VideoFetchOutcome: Sendable {
        case url(URL)
        case composition(AVAssetTransfer)
        case skippedICloud
        case corrupt
    }

    private final class VideoRequestGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<VideoFetchOutcome, Never>?
        private var requestID: PHImageRequestID = PHInvalidImageRequestID
        private var cancelled = false

        func attach(_ cont: CheckedContinuation<VideoFetchOutcome, Never>) {
            lock.lock()
            let alreadyCancelled = cancelled
            if !alreadyCancelled {
                continuation = cont
            }
            lock.unlock()
            if alreadyCancelled {
                cont.resume(returning: .skippedICloud)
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

        func finish(_ outcome: VideoFetchOutcome) {
            var cont: CheckedContinuation<VideoFetchOutcome, Never>?
            lock.lock()
            cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume(returning: outcome)
        }

        func cancel() {
            var cont: CheckedContinuation<VideoFetchOutcome, Never>?
            var reqID: PHImageRequestID = PHInvalidImageRequestID
            lock.lock()
            cancelled = true
            cont = continuation
            continuation = nil
            reqID = requestID
            lock.unlock()
            if reqID != PHInvalidImageRequestID {
                PHImageManager.default().cancelImageRequest(reqID)
            }
            cont?.resume(returning: .skippedICloud)
        }
    }

    private static func hashPhotosVideo(
        _ asset: PHAsset,
        allowNetworkAccess: Bool
    ) async -> ImageSignature {
        let opts = PHVideoRequestOptions()
        opts.deliveryMode = .mediumQualityFormat
        opts.isNetworkAccessAllowed = allowNetworkAccess

        let gate = VideoRequestGate()
        let timeoutSeconds: Int = allowNetworkAccess ? 90 : 25
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            gate.cancel()
        }

        let outcome: VideoFetchOutcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.attach(continuation)
                let reqID = PHImageManager.default().requestAVAsset(forVideo: asset, options: opts) { avAsset, _, info in
                    guard let avAsset else {
                        let inCloud = (info?[PHImageResultIsInCloudKey] as? Bool) ?? false
                        let cancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
                        let isCloudSkip = inCloud || cancelled || (!allowNetworkAccess && info?[PHImageErrorKey] != nil)
                        gate.finish(isCloudSkip ? .skippedICloud : .corrupt)
                        return
                    }
                    if let urlAsset = avAsset as? AVURLAsset {
                        gate.finish(.url(urlAsset.url))
                    } else {
                        gate.finish(.composition(AVAssetTransfer(avAsset)))
                    }
                }
                gate.setRequestID(reqID)
            }
        } onCancel: {
            gate.cancel()
        }

        watchdog.cancel()
        if Task.isCancelled { return .skippedICloud }

        switch outcome {
        case .url(let url):
            return await VideoKeyframeHasher.analyzeVideo(at: url).signature
        case .composition(let transfer):
            return await VideoKeyframeHasher.analyzeAVAsset(transfer.asset).signature
        case .skippedICloud:
            return .skippedICloud
        case .corrupt:
            return .corrupt
        }
    }
}
