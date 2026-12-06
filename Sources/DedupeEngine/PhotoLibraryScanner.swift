import AppKit
import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import Photos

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

    public init(cacheStore: HashCacheStore? = nil) {
        self.cacheStore = cacheStore ?? (try? HashCacheStore())
    }

    // MARK: - Re-cluster cached records instantaneously on UI slider/picker changes

    public nonisolated static func recluster(
        records: [ScannedItemRecord],
        algorithm: PerceptualAlgorithm,
        minSimilarityPercent: Int,
        matchRotations: Bool,
        policy: KeepPolicy,
        protectedAlbumAssetIDs: Set<String> = []
    ) -> [DuplicateGroup] {
        guard records.count >= 2 else { return [] }

        let enrichedRecords: [ScannedItemRecord] = records.map { rec in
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

        // Union exact SHA-256 matches, perceptual image clusters, and video keyframe matches together
        // so e.g. an exact PNG copy + a recompressed JPEG + a 90° rotated JPEG unite into one clean group.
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

        // 2. Tier 2: Perceptual Image & Live Photo BK-Tree clustering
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
            for idx in indices.dropFirst() {
                unite(first, idx, tier: .perceptualImage, sim: cluster.similarityPercent)
            }
        }

        // 3. Tier 3: Video keyframe matching with duration pre-filter
        let videoIndices = enrichedRecords.enumerated().compactMap { idx, rec -> Int? in
            (rec.asset.mediaKind == .video && !rec.signature.isCorrupt) ? idx : nil
        }
        for i in 0..<videoIndices.count {
            let idxA = videoIndices[i]
            let recA = enrichedRecords[idxA]
            for j in (i + 1)..<videoIndices.count {
                let idxB = videoIndices[j]
                let recB = enrichedRecords[idxB]
                let tol = max(1.5, max(recA.asset.duration, recB.asset.duration) * 0.08)
                guard abs(recA.asset.duration - recB.asset.duration) <= tol else { continue }
                let sim = PerceptualHasher.similarityPercent(recA.signature, recB.signature, algorithm: .pHash, matchRotations: matchRotations)
                if sim >= minSimilarityPercent {
                    unite(idxA, idxB, tier: .videoKeyframes, sim: sim)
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
                return lhs.pixelCount > rhs.pixelCount
            }
            groups.append(DuplicateGroup(
                matchTier: tierByRoot[root],
                similarityPercent: simByRoot[root],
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

        let resourceKeys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]
        let enumerator = FileManager.default.enumerator(
            at: folderURL,
            includingPropertiesForKeys: resourceKeys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        )

        var fileURLs: [URL] = []
        while let fileURL = enumerator?.nextObject() as? URL {
            try Task.checkCancellation()
            let ext = fileURL.pathExtension.lowercased()
            if Self.supportedImageExtensions.contains(ext) || Self.supportedVideoExtensions.contains(ext) {
                fileURLs.append(fileURL)
            }
        }

        let total = fileURLs.count
        onProgress?(ScanProgress(phase: "Indexing files", completed: 0, total: total))

        // Group file sizes first for Tier 1 exact fast-path
        struct FileMeta {
            let url: URL
            let id: String
            let byteSize: Int64
            let modDate: Date
            let creationDate: Date?
            let isVideo: Bool
        }

        var metas: [FileMeta] = []
        var sizeCounts: [Int64: Int] = [:]
        for url in fileURLs {
            let vals = try? url.resourceValues(forKeys: Set(resourceKeys))
            guard vals?.isRegularFile == true else { continue }
            let size = Int64(vals?.fileSize ?? 0)
            let mod = vals?.contentModificationDate ?? Date(timeIntervalSince1970: 0)
            let ext = url.pathExtension.lowercased()
            metas.append(FileMeta(
                url: url,
                id: url.standardizedFileURL.path,
                byteSize: size,
                modDate: mod,
                creationDate: vals?.creationDate,
                isVideo: Self.supportedVideoExtensions.contains(ext)
            ))
            if size > 0 {
                sizeCounts[size, default: 0] += 1
            }
        }

        // Compute partial digests only where byte sizes collide, then full SHA-256 on partial collisions
        var partialByID: [String: String] = [:]
        var partialCounts: [String: Int] = [:]
        for meta in metas where (sizeCounts[meta.byteSize] ?? 0) >= 2 {
            if let p = try? ExactHasher.partialDigest(for: meta.url) {
                let key = "\(meta.byteSize):\(p)"
                partialByID[meta.id] = key
                partialCounts[key, default: 0] += 1
            }
        }

        var records: [ScannedItemRecord] = []
        records.reserveCapacity(metas.count)
        var cacheHits = 0
        let needVision = (algorithm == .visionFeaturePrint)

        for (index, meta) in metas.enumerated() {
            try Task.checkCancellation()
            let modTS = meta.modDate.timeIntervalSince1970
            let needsFullSHA = (partialByID[meta.id].flatMap { partialCounts[$0] } ?? 0) >= 2

            let cached = try? await cacheStore?.lookup(assetID: meta.id, modificationTimestamp: modTS, byteSize: meta.byteSize)
            var fullSHA = cached?.fullSHA256
            if needsFullSHA && fullSHA == nil {
                fullSHA = try? ExactHasher.fullSHA256(for: meta.url)
            }

            var sig: ImageSignature
            var width = 0
            var height = 0
            var duration: TimeInterval = 0

            if let cachedSig = cached?.signature, (!needVision || cachedSig.visionPrint != nil || meta.isVideo) {
                sig = cachedSig
                cacheHits += 1
                if !meta.isVideo {
                    let info = PerceptualHasher.analyzeImageFile(at: meta.url, computeVisionPrint: false)
                    width = info.pixelWidth
                    height = info.pixelHeight
                }
            } else if meta.isVideo {
                let v = await VideoKeyframeHasher.analyzeVideo(at: meta.url)
                sig = v.signature
                duration = v.duration
                width = v.width
                height = v.height
            } else {
                let info = PerceptualHasher.analyzeImageFile(at: meta.url, computeVisionPrint: needVision)
                sig = info.signature
                width = info.pixelWidth
                height = info.pixelHeight
            }

            try? await cacheStore?.upsert(
                assetID: meta.id,
                modificationTimestamp: modTS,
                byteSize: meta.byteSize,
                partialSHA256: partialByID[meta.id],
                fullSHA256: fullSHA,
                signature: sig
            )

            let candidate = CandidateAsset(
                id: meta.id,
                filename: meta.url.lastPathComponent,
                pixelWidth: width,
                pixelHeight: height,
                byteSize: meta.byteSize,
                duration: duration,
                creationDate: meta.creationDate,
                modificationDate: meta.modDate,
                formatFidelity: MediaFormatFidelity.infer(filename: meta.url.lastPathComponent),
                mediaKind: meta.isVideo ? .video : .photo,
                isCorrupt: sig.isCorrupt,
                localFileURL: meta.url
            )
            records.append(ScannedItemRecord(asset: candidate, exactSHA256: fullSHA, signature: sig))
            onProgress?(ScanProgress(phase: "Scanning \(meta.url.lastPathComponent)", completed: index + 1, total: metas.count))
        }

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
        let total = fetchResult.count
        onProgress?(ScanProgress(phase: "Fetching Apple Photos catalog", completed: 0, total: total))

        var phAssets: [PHAsset] = []
        phAssets.reserveCapacity(total)
        fetchResult.enumerateObjects { asset, _, _ in
            if asset.mediaType == .image || asset.mediaType == .video {
                phAssets.append(asset)
            }
        }

        // Gather primary PHAssetResource metadata (filename, UTI, byte size)
        struct PHMeta {
            let asset: PHAsset
            let filename: String
            let uti: String?
            let byteSize: Int64
            let isLivePhoto: Bool
        }

        var metas: [PHMeta] = []
        metas.reserveCapacity(phAssets.count)
        var sizeCounts: [Int64: Int] = [:]

        for asset in phAssets {
            try Task.checkCancellation()
            let resources = PHAssetResource.assetResources(for: asset)
            let primary = resources.first(where: { $0.type == .photo || $0.type == .video || $0.type == .fullSizePhoto }) ?? resources.first
            let filename = primary?.originalFilename ?? "Asset-\(asset.localIdentifier.prefix(8))"
            let uti = primary?.uniformTypeIdentifier
            let size = (primary?.value(forKey: "fileSize") as? Int64) ?? 0
            let isLive = asset.mediaSubtypes.contains(.photoLive) || resources.contains(where: { $0.type == .pairedVideo })
            metas.append(PHMeta(asset: asset, filename: filename, uti: uti, byteSize: size, isLivePhoto: isLive))
            if size > 0 {
                sizeCounts[size, default: 0] += 1
            }
        }

        var records: [ScannedItemRecord] = []
        records.reserveCapacity(metas.count)
        var cacheHits = 0
        let needVision = (algorithm == .visionFeaturePrint)

        for (index, meta) in metas.enumerated() {
            try Task.checkCancellation()
            let id = meta.asset.localIdentifier
            let modDate = meta.asset.modificationDate ?? meta.asset.creationDate ?? Date(timeIntervalSince1970: 0)
            let modTS = modDate.timeIntervalSince1970
            let needsExactSHA = meta.byteSize > 0 && (sizeCounts[meta.byteSize] ?? 0) >= 2

            let cached = try? await cacheStore?.lookup(assetID: id, modificationTimestamp: modTS, byteSize: meta.byteSize)
            var fullSHA = cached?.fullSHA256
            if needsExactSHA && fullSHA == nil {
                fullSHA = await streamPrimaryResourceSHA256(for: meta.asset, allowNetworkAccess: allowICloudDownloads)
            }

            var sig: ImageSignature
            if let cachedSig = cached?.signature, (!needVision || cachedSig.visionPrint != nil || meta.asset.mediaType == .video) {
                sig = cachedSig
                cacheHits += 1
            } else if meta.asset.mediaType == .video {
                sig = await hashPhotosVideo(meta.asset, allowNetworkAccess: allowICloudDownloads)
            } else {
                sig = await hashPhotosImage(meta.asset, allowNetworkAccess: allowICloudDownloads, computeVision: needVision)
            }

            try? await cacheStore?.upsert(
                assetID: id,
                modificationTimestamp: modTS,
                byteSize: meta.byteSize,
                partialSHA256: nil,
                fullSHA256: fullSHA,
                signature: sig
            )

            let mediaKind: AssetMediaKind
            if meta.asset.mediaType == .video {
                mediaKind = .video
            } else if meta.isLivePhoto {
                mediaKind = .livePhoto
            } else {
                mediaKind = .photo
            }

            let candidate = CandidateAsset(
                id: id,
                filename: meta.filename,
                pixelWidth: meta.asset.pixelWidth,
                pixelHeight: meta.asset.pixelHeight,
                byteSize: meta.byteSize,
                duration: meta.asset.duration,
                creationDate: meta.asset.creationDate,
                modificationDate: modDate,
                formatFidelity: MediaFormatFidelity.infer(filename: meta.filename, utiIdentifier: meta.uti),
                mediaKind: mediaKind,
                isFavorite: meta.asset.isFavorite,
                inProtectedAlbum: lockedAssetIDs.contains(id),
                hasLocation: meta.asset.location != nil,
                isCorrupt: sig.isCorrupt
            )
            records.append(ScannedItemRecord(asset: candidate, exactSHA256: fullSHA, signature: sig))
            onProgress?(ScanProgress(phase: "Scanning \(meta.filename)", completed: index + 1, total: metas.count))
        }

        let groups = Self.recluster(
            records: records,
            algorithm: algorithm,
            minSimilarityPercent: minSimilarityPercent,
            matchRotations: matchRotations,
            policy: policy,
            protectedAlbumAssetIDs: lockedAssetIDs
        )
        return ScanSession(records: records, groups: groups, scannedCount: metas.count, cacheHitCount: cacheHits)
    }

    // MARK: - PhotoKit Async Helpers

    private func streamPrimaryResourceSHA256(for asset: PHAsset, allowNetworkAccess: Bool) async -> String? {
        let resources = PHAssetResource.assetResources(for: asset)
        guard let primary = resources.first(where: { $0.type == .photo || $0.type == .video || $0.type == .fullSizePhoto }) ?? resources.first else {
            return nil
        }
        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = allowNetworkAccess

        return await withCheckedContinuation { continuation in
            final class HasherBox: @unchecked Sendable {
                var hasher = SHA256()
                var resumed = false
            }
            let box = HasherBox()
            PHAssetResourceManager.default().requestData(
                for: primary,
                options: opts,
                dataReceivedHandler: { chunk in
                    box.hasher.update(data: chunk)
                },
                completionHandler: { error in
                    guard !box.resumed else { return }
                    box.resumed = true
                    if error != nil {
                        continuation.resume(returning: nil)
                    } else {
                        let hex = box.hasher.finalize().map { String(format: "%02x", $0) }.joined()
                        continuation.resume(returning: hex)
                    }
                }
            )
        }
    }

    private func hashPhotosImage(_ asset: PHAsset, allowNetworkAccess: Bool, computeVision: Bool) async -> ImageSignature {
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .exact
        opts.isNetworkAccessAllowed = allowNetworkAccess
        opts.isSynchronous = false

        let cgImage: CGImage? = await withCheckedContinuation { continuation in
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
                continuation.resume(returning: cg)
            }
        }

        guard let cgImage else { return .corrupt }
        return PerceptualHasher.analyzeCGImage(cgImage, computeVisionPrint: computeVision)
    }

    private func hashPhotosVideo(_ asset: PHAsset, allowNetworkAccess: Bool) async -> ImageSignature {
        let opts = PHVideoRequestOptions()
        opts.deliveryMode = .mediumQualityFormat
        opts.isNetworkAccessAllowed = allowNetworkAccess

        return await withCheckedContinuation { continuation in
            final class ResumeGuard: @unchecked Sendable { var done = false }
            let guardBox = ResumeGuard()
            PHImageManager.default().requestAVAsset(forVideo: asset, options: opts) { avAsset, _, _ in
                guard !guardBox.done else { return }
                guardBox.done = true
                guard let avAsset else {
                    continuation.resume(returning: .corrupt)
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
