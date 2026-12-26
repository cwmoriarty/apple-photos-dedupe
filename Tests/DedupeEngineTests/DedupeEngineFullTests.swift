import AppKit
import AVFoundation
import CryptoKit
import Foundation
import Testing
@testable import DedupeEngine

@Suite("DedupeEngine Full Pipeline", .serialized, .timeLimit(.minutes(1)))
struct DedupeEngineFullTests {

    // MARK: - Helpers to synthesize real images in memory

    private func makeScenePNGAndJPEG(rotated90: Bool = false, distinctScene: Bool = false) throws -> (png: Data, jpeg: Data) {
        let width = rotated90 ? 360 : 480
        let height = rotated90 ? 480 : 360
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))

        if rotated90 {
            ctx.translateBy(x: CGFloat(width), y: 0)
            ctx.rotate(by: .pi / 2)
        }

        let logicalW: CGFloat = 480
        let logicalH: CGFloat = 360

        if distinctScene {
            // High-frequency radial rings in bottom-right corner
            ctx.setFillColor(CGColor(red: 0.95, green: 0.92, blue: 0.85, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: logicalW, height: logicalH))
            ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.15, alpha: 1))
            for i in stride(from: 0, to: 8, by: 2) {
                let inset = CGFloat(i) * 18
                ctx.fillEllipse(in: CGRect(x: 160 + inset, y: 20 + inset, width: 280 - inset * 2, height: 280 - inset * 2))
            }
        } else {
            // Asymmetric mountain + sun landscape scene
            ctx.setFillColor(CGColor(red: 0.82, green: 0.89, blue: 0.96, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: logicalW, height: logicalH))

            // Sun in upper-left
            ctx.setFillColor(CGColor(red: 0.99, green: 0.84, blue: 0.35, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: 52, y: 230, width: 84, height: 84))

            // Dark mountain ridge on right
            ctx.setFillColor(CGColor(red: 0.14, green: 0.32, blue: 0.24, alpha: 1))
            ctx.beginPath()
            ctx.move(to: CGPoint(x: 0, y: 0))
            ctx.addLine(to: CGPoint(x: 0, y: 110))
            ctx.addLine(to: CGPoint(x: 190, y: 210))
            ctx.addLine(to: CGPoint(x: 340, y: 295))
            ctx.addLine(to: CGPoint(x: logicalW, y: 140))
            ctx.addLine(to: CGPoint(x: logicalW, y: 0))
            ctx.closePath()
            ctx.fillPath()
        }

        let cgImage = try #require(ctx.makeImage())
        let rep = NSBitmapImageRep(cgImage: cgImage)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        let jpeg = try #require(rep.representation(using: .jpeg, properties: [.compressionFactor: 0.55]))
        return (png, jpeg)
    }

    // MARK: - 1. KeepPolicy Format Fidelity & Protected Albums

    @Test("KeepPolicy prefers RAW > PNG > HEIC > JPEG and Live Photos over stills")
    func keepPolicyFormatAndLivePhotoRanking() {
        let raw = CandidateAsset(
            id: "raw",
            filename: "IMG_1001.DNG",
            pixelWidth: 4032,
            pixelHeight: 3024,
            byteSize: 24_000_000,
            creationDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let heic = CandidateAsset(
            id: "heic",
            filename: "IMG_1001.HEIC",
            pixelWidth: 4032,
            pixelHeight: 3024,
            byteSize: 25_000_000, // Even if larger byteSize, RAW fidelity wins at equal pixel count
            creationDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let protectedJPEG = CandidateAsset(
            id: "prot",
            filename: "IMG_1001_album.JPG",
            pixelWidth: 1920,
            pixelHeight: 1440,
            byteSize: 800_000,
            creationDate: Date(timeIntervalSince1970: 1_700_000_100),
            inProtectedAlbum: true
        )

        let policy = KeepPolicy()
        let rawVsHeic = policy.selectDuplicatesToStage(in: [heic, raw])
        #expect(rawVsHeic.keeperID == "raw")
        #expect(rawVsHeic.stageIDs == ["heic"])

        // Protected album locks asset and prevents staging
        let withProtected = policy.selectDuplicatesToStage(in: [raw, heic, protectedJPEG])
        #expect(withProtected.keeperID == "prot")
        #expect(withProtected.stageIDs == ["raw", "heic"])
    }

    // MARK: - 2. Tier 1 Streaming Exact Hasher

    @Test("ExactHasher computes partial head/tail and streaming SHA-256 digests accurately")
    func exactHasherStreamingDigests() throws {
        var payload = Data(repeating: 0xAB, count: 150_000)
        payload[0] = 0x11
        payload[149_999] = 0x99

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("exact-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try payload.write(to: tmp)

        let partial1 = try ExactHasher.partialDigest(for: tmp)
        let full1 = try ExactHasher.fullSHA256(for: tmp)

        let expectedHex = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        #expect(full1 == expectedHex)
        #expect(!partial1.isEmpty)

        // Mutate middle byte: partial 4KB head/tail stays identical, full SHA-256 differs
        var middleChanged = payload
        middleChanged[75_000] = 0xFF
        let tmp2 = FileManager.default.temporaryDirectory.appendingPathComponent("exact2-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: tmp2) }
        try middleChanged.write(to: tmp2)

        #expect(try ExactHasher.partialDigest(for: tmp2) == partial1)
        #expect(try ExactHasher.fullSHA256(for: tmp2) != full1)
    }

    // MARK: - 3. Tier 2 Perceptual Hashing, Corrupt Guard, and 90-Degree Rotation

    @Test("PerceptualHasher flags corrupt bytes and matches recompressed and rotated images")
    func perceptualHashesAndRotation() throws {
        let corruptResult = PerceptualHasher.analyzeImageData(Data([0xFF, 0xD8, 0x00, 0x01]))
        #expect(corruptResult.isCorrupt)

        let base = try makeScenePNGAndJPEG(rotated90: false, distinctScene: false)
        let rot90 = try makeScenePNGAndJPEG(rotated90: true, distinctScene: false)
        let other = try makeScenePNGAndJPEG(rotated90: false, distinctScene: true)

        let sigPNG = PerceptualHasher.analyzeImageData(base.png)
        let sigJPEG = PerceptualHasher.analyzeImageData(base.jpeg)
        let sigRot = PerceptualHasher.analyzeImageData(rot90.jpeg)
        let sigOther = PerceptualHasher.analyzeImageData(other.png)

        #expect(!sigPNG.isCorrupt)
        #expect(!sigJPEG.isCorrupt)

        for algo in [PerceptualAlgorithm.pHash, .dHash, .wHash] {
            let recompressSim = PerceptualHasher.similarityPercent(sigPNG, sigJPEG, algorithm: algo, matchRotations: false)
            #expect(recompressSim >= 92)

            let distinctSim = PerceptualHasher.similarityPercent(sigPNG, sigOther, algorithm: algo, matchRotations: true)
            #expect(distinctSim < 80)

            let rotOnSim = PerceptualHasher.similarityPercent(sigPNG, sigRot, algorithm: algo, matchRotations: true)
            let rotOffSim = PerceptualHasher.similarityPercent(sigPNG, sigRot, algorithm: algo, matchRotations: false)
            #expect(rotOnSim >= 90)
            #expect(rotOffSim < 82)
        }
    }

    // MARK: - 4. BK-Tree Clustering

    @Test("BKTreeClusterer re-clusters cached signatures dynamically by threshold")
    func bkTreeDynamicThresholdClustering() {
        let sigA = ImageSignature(pHashes: [0b0000], dHashes: [0], wHashes: [0], visionPrint: nil, isCorrupt: false)
        // 2 bits apart -> 62/64 = 96% similarity
        let sigB = ImageSignature(pHashes: [0b0011], dHashes: [0], wHashes: [0], visionPrint: nil, isCorrupt: false)
        // 6 bits apart -> 58/64 = 90% similarity
        let sigC = ImageSignature(pHashes: [0b111111], dHashes: [0], wHashes: [0], visionPrint: nil, isCorrupt: false)

        let items: [(id: String, sig: ImageSignature)] = [("A", sigA), ("B", sigB), ("C", sigC)]

        let clustersAt90 = BKTreeClusterer.cluster(items: items, algorithm: .pHash, minSimilarityPercent: 90, matchRotations: false)
        #expect(clustersAt90.count == 1)
        #expect(Set(clustersAt90[0].memberIDs) == Set(["A", "B", "C"]))

        let clustersAt95 = BKTreeClusterer.cluster(items: items, algorithm: .pHash, minSimilarityPercent: 95, matchRotations: false)
        #expect(clustersAt95.count == 1)
        #expect(Set(clustersAt95[0].memberIDs) == Set(["A", "B"]))
    }

    // MARK: - 5. SQLite WAL Cache & SQL Injection Safety

    @Test("HashCacheStore persists signatures, invalidates modified dates, and binds special characters safely")
    func sqliteCacheStorePersistence() async throws {
        let dbURL = FileManager.default.temporaryDirectory.appendingPathComponent("cache-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: dbURL) }

        let store = try HashCacheStore(databaseURL: dbURL)
        let trickyID = "file:///tmp/IMG_' OR 1=1; DROP TABLE asset_hashes; --.JPG"
        let sig = ImageSignature(
            pHashes: [0x1234_5678_9ABC_DEF0, 1, 2, 3],
            dHashes: [0xAAAA, 2, 3, 4],
            wHashes: [0xBBBB, 3, 4, 5],
            visionPrint: Data([1, 2, 3, 4]),
            isCorrupt: false
        )

        try await store.upsert(
            assetID: trickyID,
            modificationTimestamp: 1_700_000_123.5,
            byteSize: 4096,
            partialSHA256: "abc",
            fullSHA256: "def",
            signature: sig
        )

        let hit = try await store.lookup(assetID: trickyID, modificationTimestamp: 1_700_000_123.5, byteSize: 4096)
        let unwrapped = try #require(hit)
        #expect(unwrapped.fullSHA256 == "def")
        #expect(unwrapped.signature?.pHashes.first == 0x1234_5678_9ABC_DEF0)

        // Modified timestamp invalidates cache entry
        let miss = try await store.lookup(assetID: trickyID, modificationTimestamp: 1_700_000_999.0, byteSize: 4096)
        #expect(miss == nil)
    }

    // MARK: - 6. End-to-End Local Folder Scan

    @Test("PhotoLibraryScanner scans a local folder, elects lossless keeper, and groups rotated + recompressed copies")
    func endToEndFolderScan() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let base = try makeScenePNGAndJPEG(rotated90: false, distinctScene: false)
        let rot90 = try makeScenePNGAndJPEG(rotated90: true, distinctScene: false)
        let other = try makeScenePNGAndJPEG(rotated90: false, distinctScene: true)

        let origURL = dir.appendingPathComponent("Cascade_Original.png")
        let exactCopyURL = dir.appendingPathComponent("Cascade_Copy.png")
        let jpegURL = dir.appendingPathComponent("Cascade_Export.jpg")
        let rotURL = dir.appendingPathComponent("Cascade_Rot90.jpg")
        let otherURL = dir.appendingPathComponent("Different_Rings.png")

        try base.png.write(to: origURL)
        try base.png.write(to: exactCopyURL)
        try base.jpeg.write(to: jpegURL)
        try rot90.jpeg.write(to: rotURL)
        try other.png.write(to: otherURL)

        let dbURL = dir.appendingPathComponent("test-cache.sqlite")
        let cache = try HashCacheStore(databaseURL: dbURL)
        let scanner = PhotoLibraryScanner(cacheStore: cache)

        let session = try await scanner.scanLocalFolder(
            at: dir,
            algorithm: .pHash,
            minSimilarityPercent: 90,
            matchRotations: true,
            policy: KeepPolicy()
        )

        #expect(session.groups.count == 1)
        let group = try #require(session.groups.first)
        #expect(group.assets.count == 4)

        let keeper = try #require(group.assets.first(where: { $0.id == group.keeperID }))
        #expect(keeper.filename.hasSuffix(".png"))
        #expect(!group.assets.contains(where: { $0.filename == "Different_Rings.png" }))
    }

    // MARK: - 7. Apple Vision FeaturePrint & Tier 3 Video Keyframe Matching

    @Test("Apple Vision FeaturePrint distinguishes duplicate vs unrelated scenes and supports 90-degree rotation")
    func visionFeaturePrintSimilarity() throws {
        let base = try makeScenePNGAndJPEG(rotated90: false, distinctScene: false)
        let rot90 = try makeScenePNGAndJPEG(rotated90: true, distinctScene: false)
        let other = try makeScenePNGAndJPEG(rotated90: false, distinctScene: true)

        let sigPNG = PerceptualHasher.analyzeImageData(base.png, computeVisionPrint: true)
        let sigJPEG = PerceptualHasher.analyzeImageData(base.jpeg, computeVisionPrint: true)
        let sigRot = PerceptualHasher.analyzeImageData(rot90.jpeg, computeVisionPrint: true)
        let sigOther = PerceptualHasher.analyzeImageData(other.png, computeVisionPrint: true)

        #expect(sigPNG.visionPrint != nil)
        let dupSim = PerceptualHasher.similarityPercent(sigPNG, sigJPEG, algorithm: .visionFeaturePrint, matchRotations: false)
        let otherSim = PerceptualHasher.similarityPercent(sigPNG, sigOther, algorithm: .visionFeaturePrint, matchRotations: false)
        let rotOnSim = PerceptualHasher.similarityPercent(sigPNG, sigRot, algorithm: .visionFeaturePrint, matchRotations: true)
        let rotOnSym = PerceptualHasher.similarityPercent(sigRot, sigPNG, algorithm: .visionFeaturePrint, matchRotations: true)
        #expect(dupSim >= 85)
        #expect(otherSim < dupSim)
        #expect(rotOnSim >= 85)
        #expect(rotOnSim == rotOnSym)
    }

    @Test("Switching from pHash to Apple Vision backfills real Vision prints instead of falling back to pHash")
    func visionBackfillAfterPHashScan() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-backfill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let base = try makeScenePNGAndJPEG(rotated90: false, distinctScene: false)
        let rot90 = try makeScenePNGAndJPEG(rotated90: true, distinctScene: false)
        try base.png.write(to: dir.appendingPathComponent("Scene.png"))
        try rot90.jpeg.write(to: dir.appendingPathComponent("Scene_Rot90.jpg"))

        let cache = try HashCacheStore(databaseURL: dir.appendingPathComponent("backfill.sqlite"))
        let scanner = PhotoLibraryScanner(cacheStore: cache)
        let initial = try await scanner.scanLocalFolder(
            at: dir,
            algorithm: .pHash,
            minSimilarityPercent: 90,
            matchRotations: true,
            policy: KeepPolicy()
        )
        // Before backfill, visionPrints are empty so Vision clustering returns 0 perceptual groups (never fakes pHash as Vision)
        #expect(initial.records.allSatisfy { $0.signature.visionPrints.isEmpty })
        let beforeGroups = PhotoLibraryScanner.recluster(
            records: initial.records,
            algorithm: .visionFeaturePrint,
            minSimilarityPercent: 85,
            matchRotations: true,
            policy: KeepPolicy()
        )
        #expect(beforeGroups.isEmpty)

        // Backfill Vision prints on demand and recluster
        let backfilled = try await scanner.backfillVisionSignatures(
            for: initial.records,
            folderURL: dir,
            allowICloudDownloads: false
        )
        #expect(backfilled.allSatisfy { $0.signature.visionPrints.count == 4 })
        let afterGroups = PhotoLibraryScanner.recluster(
            records: backfilled,
            algorithm: .visionFeaturePrint,
            minSimilarityPercent: 85,
            matchRotations: true,
            policy: KeepPolicy()
        )
        #expect(afterGroups.count == 1)
        #expect(afterGroups.first?.assets.count == 2)
    }

    @Test("Clusters 400,000 perceptual hashes including degenerate identical-hash cliques in under 10 seconds")
    func scalesTo400kSignaturesWithoutHanging() {
        let total = 400_000
        var items: [(id: String, sig: ImageSignature)] = []
        items.reserveCapacity(total)

        // Deterministic splitmix64 PRNG so test is reproducible and fast
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func nextRand() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        // 1. Degenerate clique: 5,000 solid-black images with identical pHash = 0
        let zeroSig = ImageSignature(pHashes: [0, 0, 0, 0], dHashes: [0, 0, 0, 0], wHashes: [0, 0, 0, 0], isCorrupt: false)
        for i in 0..<5_000 {
            items.append(("zero-\(i)", zeroSig))
        }

        // 2. 2,000 near-duplicate rotated pairs (3 bits apart -> 95% similarity)
        for i in 0..<2_000 {
            let h0 = nextRand()
            let h90 = nextRand()
            let h180 = nextRand()
            let h270 = nextRand()
            let sigA = ImageSignature(pHashes: [h0, h90, h180, h270], dHashes: [h0], wHashes: [h0], isCorrupt: false)
            // Rotated 90 deg + 3 bit flips
            let h90Mut = h90 ^ 0b1011
            let sigB = ImageSignature(pHashes: [h90Mut, h180, h270, h0], dHashes: [h90Mut], wHashes: [h90Mut], isCorrupt: false)
            items.append(("pairA-\(i)", sigA))
            items.append(("pairB-\(i)", sigB))
        }

        // 3. Fill remaining ~391,000 distinct random photos
        while items.count < total {
            let idx = items.count
            let h0 = nextRand()
            let h90 = nextRand()
            let h180 = nextRand()
            let h270 = nextRand()
            items.append(("u-\(idx)", ImageSignature(pHashes: [h0, h90, h180, h270], dHashes: [h0], wHashes: [h0], isCorrupt: false)))
        }

        let start = ProcessInfo.processInfo.systemUptime
        let clusters = BKTreeClusterer.cluster(
            items: items,
            algorithm: .pHash,
            minSimilarityPercent: 92,
            matchRotations: true
        )
        let elapsed = ProcessInfo.processInfo.systemUptime - start

        #expect(elapsed < 10.0, "400k clustering took \(elapsed)s (must complete in < 10s)")
        // Must contain the 5,000-item zero cluster and all 2,000 rotated duplicate pairs
        let hasZeroCluster = clusters.contains { $0.memberIDs.count == 5_000 }
        #expect(hasZeroCluster)
        #expect(clusters.count >= 2_001)
    }

    @Test("pHash excludes DC bias, rotational similarity is strictly symmetric, and burst chains do not collapse into megagroups")
    func pHashDCInvarianceSymmetryAndBurstGuard() throws {
        // 1. Uniform brightness offset must not flip bit 0 of pHash
        var darkGrid = [Float](repeating: 0, count: 32 * 32)
        for r in 0..<32 {
            for c in 0..<32 {
                darkGrid[r * 32 + c] = Float((r * 7 + c * 13) % 40) - 25.0 // negative mean -> negative DC!
            }
        }
        let brightGrid = darkGrid.map { $0 + 180.0 } // positive mean -> large positive DC!
        #expect(PerceptualHasher.computePHash64(grid32: darkGrid) == PerceptualHasher.computePHash64(grid32: brightGrid))

        // 2. Rotational similarity must be strictly symmetric for pHash, dHash, and wHash
        let base = try makeScenePNGAndJPEG(rotated90: false, distinctScene: false)
        let rot90 = try makeScenePNGAndJPEG(rotated90: true, distinctScene: false)
        let sigA = PerceptualHasher.analyzeImageData(base.png)
        let sigB = PerceptualHasher.analyzeImageData(rot90.jpeg)
        for algo in [PerceptualAlgorithm.pHash, .dHash, .wHash] {
            let ab = PerceptualHasher.similarityPercent(sigA, sigB, algorithm: algo, matchRotations: true)
            let ba = PerceptualHasher.similarityPercent(sigB, sigA, algorithm: algo, matchRotations: true)
            #expect(ab == ba)
        }

        // 3. Burst chain where adjacent frames differ by 6 bits (91%), while ends differ by 24 bits (62%)
        let h0: UInt64 = 0
        let h1: UInt64 = 0b11_1111 // 6 bits from h0 (91%)
        let h2: UInt64 = 0b1111_1111_1111 // 6 bits from h1, 12 bits from h0 (81%)
        let h3: UInt64 = 0b0011_1111_1111_1111_1111 // 6 bits from h2, 18 bits from h0 (72%)
        let h4: UInt64 = 0b1111_1111_1111_1111_1111_1111 // 6 bits from h3, 24 bits from h0 (62%)
        let chainItems: [(id: String, sig: ImageSignature)] = [
            ("S0", ImageSignature(pHashes: [h0], dHashes: [0], wHashes: [0], visionPrint: nil, isCorrupt: false)),
            ("S1", ImageSignature(pHashes: [h1], dHashes: [0], wHashes: [0], visionPrint: nil, isCorrupt: false)),
            ("S2", ImageSignature(pHashes: [h2], dHashes: [0], wHashes: [0], visionPrint: nil, isCorrupt: false)),
            ("S3", ImageSignature(pHashes: [h3], dHashes: [0], wHashes: [0], visionPrint: nil, isCorrupt: false)),
            ("S4", ImageSignature(pHashes: [h4], dHashes: [0], wHashes: [0], visionPrint: nil, isCorrupt: false)),
        ]
        let clusters = BKTreeClusterer.cluster(items: chainItems, algorithm: .pHash, minSimilarityPercent: 90, matchRotations: false)
        for cluster in clusters {
            // S0 and S4 are only 62% similar and must never be placed in the same duplicate group
            #expect(!(cluster.memberIDs.contains("S0") && cluster.memberIDs.contains("S4")))
        }
    }

    @Test("EXIF orientation swaps portrait dimensions, symlinks outside folder are skipped, and corrupt signatures never poison SQLite cache")
    func exifOrientationSymlinkGuardAndNoCorruptCachePoisoning() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("audit-\(UUID().uuidString)", isDirectory: true)
        let scanDir = root.appendingPathComponent("inside", isDirectory: true)
        let outsideDir = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: scanDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Write a 480x360 buffer with EXIF Orientation = 6 (90° CW -> displayed as 360x480 portrait)
        let base = try makeScenePNGAndJPEG(rotated90: false, distinctScene: false)
        let src = try #require(CGImageSourceCreateWithData(base.png as CFData, nil))
        let cg = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        let exifURL = scanDir.appendingPathComponent("Portrait_EXIF6.jpg")
        let dest = try #require(CGImageDestinationCreateWithURL(exifURL as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cg, [kCGImagePropertyOrientation: 6] as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))

        let analyzed = PerceptualHasher.analyzeImageFile(at: exifURL)
        #expect(analyzed.pixelWidth == 360)
        #expect(analyzed.pixelHeight == 480)

        // Write an external duplicate outside scanDir and symlink it inside scanDir
        let outsideFile = outsideDir.appendingPathComponent("SecretOutside.jpg")
        try base.jpeg.write(to: outsideFile)
        let symlinkInside = scanDir.appendingPathComponent("LinkedOutside.jpg")
        try FileManager.default.createSymbolicLink(at: symlinkInside, withDestinationURL: outsideFile)

        let dbURL = root.appendingPathComponent("audit-cache.sqlite")
        let store = try HashCacheStore(databaseURL: dbURL)

        // Corrupt signature upsert must not poison SQLite cache
        try await store.upsert(
            assetID: "transient-icloud-miss",
            modificationTimestamp: 100.0,
            byteSize: 2048,
            partialSHA256: nil,
            fullSHA256: nil,
            signature: .corrupt
        )
        let cachedCorrupt = try await store.lookup(assetID: "transient-icloud-miss", modificationTimestamp: 100.0, byteSize: 2048)
        #expect(cachedCorrupt?.signature == nil)

        let scanner = PhotoLibraryScanner(cacheStore: store)
        let session = try await scanner.scanLocalFolder(
            at: scanDir,
            algorithm: .pHash,
            minSimilarityPercent: 88,
            matchRotations: true,
            policy: KeepPolicy()
        )
        // Only Portrait_EXIF6.jpg should be scanned; LinkedOutside.jpg symlink must be ignored
        #expect(session.scannedCount == 1)
        #expect(session.records.first?.asset.filename == "Portrait_EXIF6.jpg")
    }

    @Test("VideoKeyframeHasher groups resized and rotated duplicate video clips and preserves dimensions on cached repeat scans")
    func videoKeyframeDeduplication() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vid-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hiResURL = dir.appendingPathComponent("Clip_1080p.mp4")
        let loResURL = dir.appendingPathComponent("Clip_480p.mp4")
        let rotURL = dir.appendingPathComponent("Clip_Rot90.mp4")
        let diffURL = dir.appendingPathComponent("OtherClip.mp4")

        try await writeTestMP4(to: hiResURL, width: 320, height: 240, rotated90: false, distinctScene: false)
        try await writeTestMP4(to: loResURL, width: 160, height: 120, rotated90: false, distinctScene: false)
        try await writeTestMP4(to: rotURL, width: 240, height: 320, rotated90: true, distinctScene: false)
        try await writeTestMP4(to: diffURL, width: 320, height: 240, rotated90: false, distinctScene: true)

        let cache = try HashCacheStore(databaseURL: dir.appendingPathComponent("vid-cache.sqlite"))
        let scanner = PhotoLibraryScanner(cacheStore: cache)
        let session1 = try await scanner.scanLocalFolder(
            at: dir,
            algorithm: .pHash,
            minSimilarityPercent: 88,
            matchRotations: true,
            policy: KeepPolicy()
        )

        #expect(session1.groups.count == 1)
        let group1 = try #require(session1.groups.first)
        #expect(group1.matchTier == .videoKeyframes)
        #expect(group1.assets.count == 3)
        let keeper1 = try #require(group1.assets.first(where: { $0.id == group1.keeperID }))
        #expect(keeper1.filename == "Clip_1080p.mp4")

        // Second scan hits SQLite cache and MUST preserve video pixel dimensions & duration so Clip_1080p.mp4 still wins!
        let session2 = try await scanner.scanLocalFolder(
            at: dir,
            algorithm: .pHash,
            minSimilarityPercent: 88,
            matchRotations: true,
            policy: KeepPolicy()
        )
        #expect(session2.cacheHitCount == 4)
        let group2 = try #require(session2.groups.first)
        #expect(group2.assets.count == 3)
        let keeper2 = try #require(group2.assets.first(where: { $0.id == group2.keeperID }))
        #expect(keeper2.filename == "Clip_1080p.mp4")
        #expect(keeper2.pixelWidth == 320)
        #expect(keeper2.pixelHeight == 240)
        #expect(keeper2.duration > 0.5)
    }

    private func writeTestMP4(to url: URL, width: Int, height: Int, rotated90: Bool = false, distinctScene: Bool) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32ARGB),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attrs)
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "DedupeEngineTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "AVAssetWriter failed to start writing",
            ])
        }
        writer.startSession(atSourceTime: .zero)

        let sceneData = try makeScenePNGAndJPEG(rotated90: rotated90, distinctScene: distinctScene).png
        let nsImg = try #require(NSImage(data: sceneData))
        let cgImg = try #require(nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil))

        for frame in 0..<12 {
            let deadline = ContinuousClock.now + .seconds(5)
            while !input.isReadyForMoreMediaData {
                if writer.status != .writing {
                    throw writer.error ?? NSError(domain: "DedupeEngineTests", code: 3, userInfo: [
                        NSLocalizedDescriptionKey: "AVAssetWriter stopped accepting media (status=\(writer.status.rawValue))",
                    ])
                }
                if ContinuousClock.now >= deadline {
                    writer.cancelWriting()
                    throw NSError(domain: "DedupeEngineTests", code: 4, userInfo: [
                        NSLocalizedDescriptionKey: "Timed out waiting for AVAssetWriterInput readiness",
                    ])
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            var pbOut: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32ARGB, attrs as CFDictionary, &pbOut)
            let pb = try #require(pbOut)
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb) {
                let ctx = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                )
                ctx?.draw(cgImg, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            let time = CMTime(value: CMTimeValue(frame), timescale: 10)
            guard adaptor.append(pb, withPresentationTime: time) else {
                throw writer.error ?? NSError(domain: "DedupeEngineTests", code: 5, userInfo: [
                    NSLocalizedDescriptionKey: "AVAssetWriterInputPixelBufferAdaptor append failed",
                ])
            }
        }

        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed {
            throw writer.error ?? NSError(domain: "DedupeEngineTests", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "AVAssetWriter failed to complete: status=\(writer.status.rawValue)",
            ])
        }
    }

    @Test("PhotoKit callback evaluator never strands continuations on terminal degraded iCloud, error, or cancelled callbacks")
    func photoKitCallbackDispositionPreventsScanHang() {
        // 1. iCloud-only item with network disallowed and nil image (PhotoKit delivers degraded=true once and stops)
        #expect(
            PhotoLibraryScanner.evaluatePhotoKitImageCallback(
                hasImage: false,
                imageWidth: 0,
                imageHeight: 0,
                isDegraded: true,
                isCancelled: false,
                hasError: false,
                isInCloud: true,
                allowNetworkAccess: false
            ) == .skipICloud
        )

        // 2. iCloud-only item with network disallowed and tiny 64px micro-thumb -> skipICloud rather than poisoning hash cache
        #expect(
            PhotoLibraryScanner.evaluatePhotoKitImageCallback(
                hasImage: true,
                imageWidth: 64,
                imageHeight: 48,
                isDegraded: true,
                isCancelled: false,
                hasError: true,
                isInCloud: true,
                allowNetworkAccess: false
            ) == .skipICloud
        )

        // 3. iCloud-only item with network disallowed but valid 512x384 local synced preview -> hash local preview immediately
        #expect(
            PhotoLibraryScanner.evaluatePhotoKitImageCallback(
                hasImage: true,
                imageWidth: 512,
                imageHeight: 384,
                isDegraded: true,
                isCancelled: false,
                hasError: false,
                isInCloud: true,
                allowNetworkAccess: false
            ) == .useImage
        )

        // 4. Cancelled degraded callback -> must terminate immediately
        #expect(
            PhotoLibraryScanner.evaluatePhotoKitImageCallback(
                hasImage: true,
                imageWidth: 512,
                imageHeight: 512,
                isDegraded: true,
                isCancelled: true,
                hasError: false,
                isInCloud: false,
                allowNetworkAccess: true
            ) == .skipICloud
        )

        // 5. Local corrupt asset where PhotoKit emits degraded=true + error + nil image -> failCorrupt immediately
        #expect(
            PhotoLibraryScanner.evaluatePhotoKitImageCallback(
                hasImage: false,
                imageWidth: 0,
                imageHeight: 0,
                isDegraded: true,
                isCancelled: false,
                hasError: true,
                isInCloud: false,
                allowNetworkAccess: true
            ) == .failCorrupt
        )

        // 6. Normal two-stage local PhotoKit delivery: opportunistic degraded preview with no error/cloud block waits for HQ
        #expect(
            PhotoLibraryScanner.evaluatePhotoKitImageCallback(
                hasImage: true,
                imageWidth: 120,
                imageHeight: 90,
                isDegraded: true,
                isCancelled: false,
                hasError: false,
                isInCloud: false,
                allowNetworkAccess: false
            ) == .waitForHighQuality
        )

        // 7. Final non-degraded callback uses image
        #expect(
            PhotoLibraryScanner.evaluatePhotoKitImageCallback(
                hasImage: true,
                imageWidth: 512,
                imageHeight: 384,
                isDegraded: false,
                isCancelled: false,
                hasError: false,
                isInCloud: false,
                allowNetworkAccess: false
            ) == .useImage
        )
    }

    @Test("HashCacheStore merges legacy WAL and v1.0.0 6-column SQLite caches even when destination database already exists")
    func legacyCacheAttachMergeMigration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cache-mig-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Create a WAL-mode legacy PhotosDedupe database with live rows
        let legacy11Dir = root.appendingPathComponent("PhotosDedupe", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy11Dir, withIntermediateDirectories: true)
        let legacy11URL = legacy11Dir.appendingPathComponent("hash_cache_v1.sqlite")
        do {
            let legacyStore = try HashCacheStore(databaseURL: legacy11URL)
            let sig = ImageSignature(pHashes: [0x1122_3344_5566_7788], dHashes: [0x99AA_BBCC_DDEE_FF00], wHashes: [0x1234_5678_9ABC_DEF0], isCorrupt: false)
            try await legacyStore.upsert(
                assetID: "legacy-wal-asset-1",
                modificationTimestamp: 1700000000.0,
                byteSize: 4096,
                pixelWidth: 4032,
                pixelHeight: 3024,
                filename: "IMG_0001.HEIC",
                uti: "public.heic",
                partialSHA256: nil,
                fullSHA256: "abc123sha",
                signature: sig
            )
        }

        // 2. Create a destination apple-photos-dedupe DB that ALREADY exists with a different row (simulating early launch)
        let destDir = root.appendingPathComponent("apple-photos-dedupe", isDirectory: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        let destURL = destDir.appendingPathComponent("hash_cache_v1.sqlite")
        let destStore = try HashCacheStore(databaseURL: destURL)
        let existingSig = ImageSignature(pHashes: [0xAAAA_BBBB_CCCC_DDDD], dHashes: [1], wHashes: [2], isCorrupt: false)
        try await destStore.upsert(
            assetID: "existing-dest-asset",
            modificationTimestamp: 1700000500.0,
            byteSize: 8192,
            pixelWidth: 8064,
            pixelHeight: 6048,
            filename: "IMG_9999.DNG",
            uti: "com.adobe.raw-image",
            partialSHA256: nil,
            fullSHA256: nil,
            signature: existingSig
        )

        // 3. Import legacy WAL DB and verify both existing and legacy rows are present, then legacy DB is archived
        let importedCount = try await destStore.importLegacyCacheIfPresent(from: legacy11URL)
        #expect(importedCount == 1)
        let all = try await destStore.loadAll()
        #expect(all.count == 2)
        #expect(all["legacy-wal-asset-1"]?.pixelWidth == 4032)
        #expect(all["legacy-wal-asset-1"]?.filename == "IMG_0001.HEIC")
        #expect(all["legacy-wal-asset-1"]?.signature?.pHashes.first == 0x1122_3344_5566_7788)
        #expect(all["existing-dest-asset"]?.pixelWidth == 8064)
        #expect(!FileManager.default.fileExists(atPath: legacy11URL.path))

        // Calling import a second time is an idempotent no-op
        let secondCount = try await destStore.importLegacyCacheIfPresent(from: legacy11URL)
        #expect(secondCount == 0)
    }

    @Test("BKTreeClusterer large-scale (> 2,500 items) Vision multi-probe LSH recovers rotated 92% cosine duplicates and honors cancellation")
    func largeScaleVisionLSHRecallAndCancellation() {
        let dim = 128
        var rng: UInt64 = 0xCAFE_BABE_1234_5678
        func nextGaussianApprox() -> Float {
            var sum: Float = 0
            for _ in 0..<4 {
                rng &+= 0x9E37_79B9_7F4A_7C15
                var z = rng
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                z ^= (z >> 31)
                sum += Float(z & 0xFFFF) / 65535.0 - 0.5
            }
            return sum
        }
        func makeUnitData(_ vec: [Float]) -> Data {
            var normSq: Float = 0
            for x in vec { normSq += x * x }
            let inv = 1.0 / max(1e-6, sqrt(normSq))
            let unit = vec.map { $0 * inv }
            return unit.withUnsafeBufferPointer { Data(buffer: $0) }
        }
        func randomUnitVector() -> [Float] {
            var v = (0..<dim).map { _ in nextGaussianApprox() }
            var normSq: Float = 0
            for x in v { normSq += x * x }
            let inv = 1.0 / max(1e-6, sqrt(normSq))
            for i in 0..<dim { v[i] *= inv }
            return v
        }

        let total = 2_600
        var items: [(id: String, sig: ImageSignature)] = []
        items.reserveCapacity(total + 1)

        var baseVec: [Float] = []
        for i in 0..<total {
            let u0 = randomUnitVector()
            if i == 42 { baseVec = u0 }
            let prints = [makeUnitData(u0), makeUnitData(randomUnitVector()), makeUnitData(randomUnitVector()), makeUnitData(randomUnitVector())]
            items.append(("vis-\(i)", ImageSignature(pHashes: [], dHashes: [], wHashes: [], visionPrints: prints, isCorrupt: false)))
        }

        // Plant a rotated ~94% cosine duplicate of vis-42 placed in orientation slot 2 (180 degrees)
        let noise = randomUnitVector()
        var perturbed = [Float](repeating: 0, count: dim)
        for k in 0..<dim {
            perturbed[k] = 0.94 * baseVec[k] + 0.34 * noise[k]
        }
        let rotatedPrints = [
            makeUnitData(randomUnitVector()),
            makeUnitData(randomUnitVector()),
            makeUnitData(perturbed),
            makeUnitData(randomUnitVector()),
        ]
        // Note: symmetric Vision similarity compares printsA[0] against printsB[0..3] AND printsB[0] against printsA[0..3]!
        // When an image is rotated 180°, its upright slot printsB[0] equals the 180°-rotated view of A (which is A's slot 2),
        // AND B's slot 2 equals A's upright slot printsA[0]! So putting perturbed in rotatedPrints[2] matches printsA[0] vs rotatedPrints[2].
        items.append(("vis-42-rot180", ImageSignature(pHashes: [], dHashes: [], wHashes: [], visionPrints: rotatedPrints, isCorrupt: false)))

        // Cancellation callback must abort immediately
        let cancelled = BKTreeClusterer.cluster(
            items: items,
            algorithm: .visionFeaturePrint,
            minSimilarityPercent: 90,
            matchRotations: true,
            isCancelled: { true }
        )
        #expect(cancelled.isEmpty)

        let clusters = BKTreeClusterer.cluster(
            items: items,
            algorithm: .visionFeaturePrint,
            minSimilarityPercent: 90,
            matchRotations: true
        )
        let matched = clusters.contains { Set($0.memberIDs).isSuperset(of: ["vis-42", "vis-42-rot180"]) }
        #expect(matched)
    }

    @Test("DuplicateReportExporter serializes accurate JSON and formula-safe RFC-4180 CSV across keeper overrides, skipped, protected, and staged items")
    func duplicateReportExporterJSONAndCSV() throws {
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let a1 = CandidateAsset(
            id: "id-raw",
            filename: "IMG_001.DNG",
            pixelWidth: 8064,
            pixelHeight: 6048,
            byteSize: 40_000_000,
            creationDate: fixedDate,
            formatFidelity: .raw,
            mediaKind: .photo,
            isFavorite: false,
            inProtectedAlbum: false,
            hasLocation: true
        )
        let a2 = CandidateAsset(
            id: "id-heic",
            filename: "IMG_001, \"copy\".HEIC",
            pixelWidth: 4032,
            pixelHeight: 3024,
            byteSize: 2_500_000,
            creationDate: fixedDate,
            formatFidelity: .heic,
            mediaKind: .photo
        )
        let a3 = CandidateAsset(
            id: "id-skip",
            filename: "=SUM(1,2)_chat.JPG",
            pixelWidth: 2048,
            pixelHeight: 1536,
            byteSize: 900_000,
            creationDate: fixedDate,
            formatFidelity: .lossyCompressed,
            mediaKind: .photo
        )
        let a4 = CandidateAsset(
            id: "id-fav",
            filename: "IMG_001_fav.JPG",
            pixelWidth: 2048,
            pixelHeight: 1536,
            byteSize: 850_000,
            creationDate: fixedDate,
            formatFidelity: .lossyCompressed,
            mediaKind: .photo,
            isFavorite: true
        )

        let group = DuplicateGroup(
            id: "grp-1",
            matchTier: .perceptualImage,
            similarityPercent: 96,
            assets: [a1, a2, a3, a4],
            keeperID: "id-raw",
            stageIDs: ["id-heic", "id-skip"]
        )

        let report = DuplicateReportExporter.buildReport(
            groups: [group],
            source: "Apple Photos",
            algorithm: .pHash,
            similarityThresholdPercent: 92,
            matchRotations: true,
            protectFavorites: true,
            scannedAssetCount: 120,
            preferredKeeperIDs: [],
            excludedAssetIDs: ["id-skip"],
            stagedAssetIDs: [],
            generatedAt: fixedDate
        )

        #expect(report.summary.duplicateGroupCount == 1)
        #expect(report.summary.stageableCandidateCount == 1)
        #expect(report.summary.reclaimableBytes == 2_500_000)

        let items = try #require(report.groups.first?.items)
        #expect(items.count == 4)
        #expect(items[0].disposition == .keeper)
        #expect(items[1].disposition == .stage)
        #expect(items[2].disposition == .skipped)
        #expect(items[3].disposition == .protected)

        // JSON round-trip check
        let jsonData = try DuplicateReportExporter.encodeJSON(report)
        let decoded = try JSONDecoder().decode(DuplicateExportReport.self, from: jsonData)
        #expect(decoded == report)

        // CSV RFC-4180 quoting + spreadsheet formula-injection neutralization check
        let csvData = DuplicateReportExporter.encodeCSV(report)
        let csvText = try #require(String(data: csvData, encoding: .utf8))
        let lines = csvText.split(separator: "\r\n", omittingEmptySubsequences: false)
        // Header + 4 items + trailing empty element after final CRLF
        #expect(lines.count == 6)
        #expect(lines[0].starts(with: "group_index,group_id,match_tier,similarity_percent,disposition,decision_reason,filename,"))
        // Comma and quotes in IMG_001, "copy".HEIC must be RFC-4180 escaped as "IMG_001, ""copy"".HEIC"
        #expect(csvText.contains("\"IMG_001, \"\"copy\"\".HEIC\""))
        // Leading '=' in filename must be neutralized with leading apostrophe so spreadsheets do not execute formulas
        #expect(csvText.contains("'=SUM(1,2)_chat.JPG"))
    }

    @Test("HashCacheStore clears stale SHA-256 and byte_size when mod_timestamp changes and round-trips compact binary APD1 signatures alongside legacy JSON")
    func cacheCoherencyOnModifiedAssetAndBinaryCodec() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cache-coherency-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("coherency.sqlite")
        let store = try HashCacheStore(databaseURL: dbURL)

        let origSig = ImageSignature(
            pHashes: [0x1111_2222_3333_4444, 0x5555_6666_7777_8888, 0x9999_AAAA_BBBB_CCCC, 0xDDDD_EEEE_FFFF_0000],
            dHashes: [1, 2, 3, 4],
            wHashes: [5, 6, 7, 8],
            visionPrints: [Data([1, 2, 3, 4, 5, 6, 7, 8])],
            videoFrameHashes: [0xCAFE, 0xBABE, 0xFACE],
            videoRotationalFrameHashes: [[0xCAFE, 1, 2, 3], [0xBABE, 4, 5, 6], [0xFACE, 7, 8, 9]],
            isCorrupt: false
        )

        // 1. Initial insert with full SHA-256 and partial digest
        try await store.upsert(
            assetID: "edited-photo",
            modificationTimestamp: 1000.0,
            byteSize: 5_000_000,
            pixelWidth: 4032,
            pixelHeight: 3024,
            filename: "IMG_100.JPG",
            uti: "public.jpeg",
            partialSHA256: "5000000:oldpartial",
            fullSHA256: "old-full-sha256",
            signature: origSig
        )

        let hit1 = try #require(await store.lookup(assetID: "edited-photo", modificationTimestamp: 1000.0, byteSize: 5_000_000))
        #expect(hit1.fullSHA256 == "old-full-sha256")
        #expect(hit1.signature == origSig)

        // 2. Same mod_timestamp enrichment (e.g., Vision backfill with nil fullSHA256) MUST preserve fullSHA256 & byteSize
        try await store.upsert(
            assetID: "edited-photo",
            modificationTimestamp: 1000.0,
            byteSize: 0,
            partialSHA256: nil,
            fullSHA256: nil,
            signature: origSig
        )
        let hitSameMod = try #require(await store.lookup(assetID: "edited-photo", modificationTimestamp: 1000.0))
        #expect(hitSameMod.fullSHA256 == "old-full-sha256")
        #expect(hitSameMod.byteSize == 5_000_000)

        // 3. Asset is EDITED (mod_timestamp changes to 2000.0) and now has a unique size (so partial/full SHA are nil)
        let editedSig = ImageSignature(
            pHashes: [0xAAAA_BBBB_CCCC_DDDD, 10, 20, 30],
            dHashes: [11, 12, 13, 14],
            wHashes: [21, 22, 23, 24],
            isCorrupt: false
        )
        try await store.upsert(
            assetID: "edited-photo",
            modificationTimestamp: 2000.0,
            byteSize: 3_200_000,
            pixelWidth: 2048,
            pixelHeight: 1536,
            filename: "IMG_100.JPG",
            uti: "public.jpeg",
            partialSHA256: nil,
            fullSHA256: nil,
            signature: editedSig
        )

        let hitEdited = try #require(await store.lookup(assetID: "edited-photo", modificationTimestamp: 2000.0, byteSize: 3_200_000))
        #expect(hitEdited.fullSHA256 == nil)
        #expect(hitEdited.partialSHA256 == nil)
        #expect(hitEdited.byteSize == 3_200_000)
        #expect(hitEdited.pixelWidth == 2048)
        #expect(hitEdited.signature == editedSig)

        // Binary APD1 wire format must be compact and transparently decode both APD1 and legacy JSON
        let binaryBlob = HashCacheStore.encodeSignatureBinary(origSig)
        #expect(binaryBlob.starts(with: [0x41, 0x50, 0x44, 0x31])) // "APD1"
        #expect(HashCacheStore.decodeSignature(binaryBlob) == origSig)

        let legacyJSON = try JSONEncoder().encode(editedSig)
        #expect(HashCacheStore.decodeSignature(legacyJSON) == editedSig)
    }

    @Test("PerceptualHasher separates solid-white vs solid-black flat frames while matching identical solid frames")
    func flatSolidImagesDoNotFalseCollideAcrossLuminance() {
        let solidBlack = [Float](repeating: 0.0, count: 32 * 32)
        let nearBlack = [Float](repeating: 1.0, count: 32 * 32)
        let solidWhite = [Float](repeating: 255.0, count: 32 * 32)

        let pBlack1 = PerceptualHasher.computePHash64(grid32: solidBlack)
        let pBlack2 = PerceptualHasher.computePHash64(grid32: nearBlack)
        let pWhite = PerceptualHasher.computePHash64(grid32: solidWhite)
        #expect(pBlack1 == pBlack2)
        #expect((pBlack1 ^ pWhite).nonzeroBitCount >= 20)

        let dBlack = PerceptualHasher.computeDHash64(grid32: solidBlack)
        let dWhite = PerceptualHasher.computeDHash64(grid32: solidWhite)
        #expect((dBlack ^ dWhite).nonzeroBitCount >= 20)

        let wBlack = PerceptualHasher.computeWHash64(grid32: solidBlack)
        let wWhite = PerceptualHasher.computeWHash64(grid32: solidWhite)
        #expect((wBlack ^ wWhite).nonzeroBitCount >= 20)
    }

    @Test("PhotoLibraryScanner recluster unlocks unchecked protected albums and clusters videos via star-pivot medoid selection")
    func reclusterUnlocksProtectedAlbumAndUsesVideoStarPivot() throws {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let lockedPhoto = CandidateAsset(
            id: "photo-1",
            filename: "IMG_1.JPG",
            pixelWidth: 2000,
            pixelHeight: 1500,
            byteSize: 1_000_000,
            creationDate: baseDate,
            inProtectedAlbum: true
        )
        let rawPhoto = CandidateAsset(
            id: "photo-2",
            filename: "IMG_1.DNG",
            pixelWidth: 4000,
            pixelHeight: 3000,
            byteSize: 25_000_000,
            creationDate: baseDate,
            inProtectedAlbum: false
        )
        let sig = ImageSignature(pHashes: [0x1234, 0x1234, 0x1234, 0x1234], dHashes: [0], wHashes: [0], isCorrupt: false)
        let photoRecords = [
            ScannedItemRecord(asset: lockedPhoto, exactSHA256: nil, signature: sig),
            ScannedItemRecord(asset: rawPhoto, exactSHA256: nil, signature: sig),
        ]

        // When explicit protectedAlbumAssetIDs is empty (user unchecked the album), photo-1 MUST unlock so rawPhoto wins!
        let unlockedGroups = PhotoLibraryScanner.recluster(
            records: photoRecords,
            algorithm: .pHash,
            minSimilarityPercent: 90,
            matchRotations: true,
            policy: KeepPolicy(),
            protectedAlbumAssetIDs: []
        )
        let grp = unlockedGroups.first
        #expect(grp?.keeperID == "photo-2")
        #expect(grp?.assets.first(where: { $0.id == "photo-1" })?.inProtectedAlbum == false)

        // Tier 3 Video Star-Pivot Medoid test:
        // V0 (10.0s) is 89% similar to V1 (10.1s), V1 and V2 (10.2s) are 100% identical, V0 vs V2 is 84% (< 88% threshold).
        // Wait: if V0 vs V1 is 89% and V1 vs V2 is 100%, V1 has degree 2 (highest degree!) so V1 is chosen as pivot
        // and groups {V0, V1, V2} OR if V1 is slightly closer to V2, V2 is never orphaned!
        let fBase: UInt64 = 0x0000_0000_0000_0000
        // Flip 7 bits per frame -> 21/192 bits = 89% similarity
        let fBorderline: UInt64 = 0b0111_1111
        // Flip 10 different bits in frame 0..2 so V0 vs V2 differs by 33/192 bits (83%), while V1 vs V2 differs by 3/192 bits (98%)
        let fNearDup: UInt64 = 0b0000_0001_0000_0000
        let fBorderlineFar: UInt64 = 0b0000_0011_1111_1111 // 10 bits from fBase (84% with fBase, 83% with fNearDup) -> use 7 bits for V0 vs V1:
        _ = fBorderlineFar

        // Construct exact 3-frame hashes:
        // V0: 7 bits in bits 0..6 -> dist(V0, V1) = 7*3 = 21 bits (89%)
        // V1: 0 -> dist(V1, V2) = 3*3 = 9 bits (95%)
        // V2: 3 bits in bits 10..12 -> dist(V0, V2) = 10*3 = 30 bits (84% < 88%)
        let hV0 = fBorderline
        let hV1 = fBase
        let hV2: UInt64 = 0b111 << 10
        let _ = fNearDup

        let sigV0 = ImageSignature(pHashes: [hV0], dHashes: [], wHashes: [], videoFrameHashes: [hV0, hV0, hV0], isCorrupt: false)
        let sigV1 = ImageSignature(pHashes: [hV1], dHashes: [], wHashes: [], videoFrameHashes: [hV1, hV1, hV1], isCorrupt: false)
        let sigV2 = ImageSignature(pHashes: [hV2], dHashes: [], wHashes: [], videoFrameHashes: [hV2, hV2, hV2], isCorrupt: false)

        let v0 = CandidateAsset(id: "V0", filename: "ShortBorderline.mp4", pixelWidth: 1920, pixelHeight: 1080, byteSize: 5_000_000, duration: 10.0, creationDate: baseDate, mediaKind: .video)
        let v1 = CandidateAsset(id: "V1", filename: "Main1080p.mp4", pixelWidth: 1920, pixelHeight: 1080, byteSize: 10_000_000, duration: 10.1, creationDate: baseDate, mediaKind: .video)
        let v2 = CandidateAsset(id: "V2", filename: "Main4K.mp4", pixelWidth: 3840, pixelHeight: 2160, byteSize: 25_000_000, duration: 10.2, creationDate: baseDate, mediaKind: .video)

        let vidGroups = PhotoLibraryScanner.recluster(
            records: [
                ScannedItemRecord(asset: v0, exactSHA256: nil, signature: sigV0),
                ScannedItemRecord(asset: v1, exactSHA256: nil, signature: sigV1),
                ScannedItemRecord(asset: v2, exactSHA256: nil, signature: sigV2),
            ],
            algorithm: .pHash,
            minSimilarityPercent: 88,
            matchRotations: false,
            policy: KeepPolicy()
        )
        // V1 (degree 2) must be chosen as star pivot, so V2 (Main4K.mp4) MUST NOT be orphaned!
        let vidGroup = try #require(vidGroups.first)
        let vidIDs = Set(vidGroup.assets.map(\.id))
        #expect(vidIDs.isSuperset(of: ["V1", "V2"]))
        #expect(vidGroup.keeperID == "V2")
    }

    @Test("BKTreeClusterer finds 98% match inside dense neighborhood exceeding 256 looser neighbors")
    func denseClusterDoesNotTruncateCloseDuplicate() {
        // Base hash = 0. Create 320 distinct hashes at distance 5 (92%) in block 0 (low 16 bits, 1 bit flip in block 0 + 4 bits in block 1)
        // AND 1 close duplicate at distance 1 (98%) with 1 bit flip in block 3 (bit 60).
        var items: [(id: String, sig: ImageSignature)] = []
        items.append(("anchor", ImageSignature(pHashes: [0], dHashes: [0], wHashes: [0], isCorrupt: false)))

        var generated = 0
        outer: for b1 in 0..<16 {
            for b2 in (b1 + 1)..<16 {
                for b3 in (b2 + 1)..<16 {
                    // Bits in block 1 (bits 16..31): exact match on block 0, 2, 3 -> 0-error match on block 0!
                    let h: UInt64 = (UInt64(1) << UInt64(16 + b1))
                        | (UInt64(1) << UInt64(16 + b2))
                        | (UInt64(1) << UInt64(16 + b3))
                        | (UInt64(1) << 32)
                        | (UInt64(1) << 33)
                    items.append(("loose-\(generated)", ImageSignature(pHashes: [h], dHashes: [0], wHashes: [0], isCorrupt: false)))
                    generated += 1
                    if generated >= 320 { break outer }
                }
            }
        }

        // Plant a 98% (1-bit) near-exact duplicate differing only in bit 60 (block 3)
        let closeHash: UInt64 = UInt64(1) << 60
        items.append(("close-dup", ImageSignature(pHashes: [closeHash], dHashes: [0], wHashes: [0], isCorrupt: false)))

        let clusters = BKTreeClusterer.cluster(
            items: items,
            algorithm: .pHash,
            minSimilarityPercent: 92,
            matchRotations: false
        )
        let foundPair = clusters.contains { Set($0.memberIDs).isSuperset(of: ["anchor", "close-dup"]) }
        #expect(foundPair)
    }

    @Test("PhotoKit callback accepts 160x120 synced Optimize-Mac-Storage preview for perceptual hashing")
    func photoKitCallbackAcceptsMediumSyncedPreview() {
        #expect(
            PhotoLibraryScanner.evaluatePhotoKitImageCallback(
                hasImage: true,
                imageWidth: 160,
                imageHeight: 120,
                isDegraded: true,
                isCancelled: false,
                hasError: false,
                isInCloud: true,
                allowNetworkAccess: false
            ) == .useImage
        )
    }

    @Test("Archival HTML contact-sheet export escapes untrusted HTML, embeds JPEG thumbnails, and includes decision reasons")
    func htmlContactSheetReportEscapesUntrustedStringsAndEmbedsThumbnails() throws {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let keeper = CandidateAsset(
            id: "k1",
            filename: "IMG_RAW_<script>alert(1)</script>.DNG",
            pixelWidth: 8064,
            pixelHeight: 6048,
            byteSize: 42_000_000,
            creationDate: baseDate,
            isFavorite: true,
            hasLocation: true
        )
        let cand = CandidateAsset(
            id: "c1",
            filename: "\"evil\" & <b>copy</b>.JPG",
            pixelWidth: 4032,
            pixelHeight: 3024,
            byteSize: 2_400_000,
            creationDate: baseDate.addingTimeInterval(10)
        )
        let group = DuplicateGroup(
            matchTier: .perceptualImage,
            similarityPercent: 96,
            assets: [keeper, cand],
            keeperID: keeper.id,
            stageIDs: [cand.id]
        )

        let report = DuplicateReportExporter.buildReport(
            groups: [group],
            source: "Apple Photos",
            algorithm: .pHash,
            similarityThresholdPercent: 92,
            matchRotations: true,
            protectFavorites: true,
            scannedAssetCount: 50_000,
            scanElapsedSeconds: 0.50
        )
        #expect(report.groups[0].items[1].decisionReason == "Locked Favorite")

        let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let htmlData = DuplicateReportExporter.encodeHTML(report, thumbnailsByAssetID: ["k1": fakeJPEG])
        let html = try #require(String(data: htmlData, encoding: .utf8))

        #expect(!html.contains("<script>alert(1)</script>"))
        #expect(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
        #expect(html.contains("&quot;evil&quot; &amp; &lt;b&gt;copy&lt;/b&gt;.JPG"))
        #expect(html.contains("data:image/jpeg;base64,/9j/2Q=="))
        #expect(html.contains("Locked Favorite"))
        #expect(html.contains("100,000 items/s"))
    }

    @Test("Optical difference map stays uniform charcoal for identical frames and highlights pixel edits")
    func opticalDifferenceMapHighlightsPixelEditsAndMatchesIdenticalFrames() throws {
        func makeImage(withWhitePatch: Bool) throws -> CGImage {
            let w = 64, h = 64
            let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            for y in 0..<h {
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    let isPatch = withWhitePatch && x >= 24 && x < 40 && y >= 24 && y < 40
                    buf[i] = isPatch ? 250 : UInt8((x * 3 + y * 2) % 200)
                    buf[i + 1] = isPatch ? 250 : UInt8((x * 2 + y * 3) % 200)
                    buf[i + 2] = isPatch ? 250 : UInt8((x + y * 4) % 200)
                    buf[i + 3] = 255
                }
            }
            let ctx = try #require(CGContext(
                data: &buf,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: srgb,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ))
            return try #require(ctx.makeImage())
        }

        let imgA = try makeImage(withWhitePatch: false)
        let imgB = try makeImage(withWhitePatch: true)

        let sameDiff = try #require(PerceptualHasher.renderDifferenceCGImage(keeper: imgA, candidate: imgA, maxDimension: 64))
        let editDiff = try #require(PerceptualHasher.renderDifferenceCGImage(keeper: imgA, candidate: imgB, maxDimension: 64))

        func maxRedChannel(_ img: CGImage) -> UInt8 {
            let w = img.width, h = img.height
            var px = [UInt8](repeating: 0, count: w * h * 4)
            let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = CGContext(
                data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )!
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            var maxR: UInt8 = 0
            for i in stride(from: 0, to: px.count, by: 4) {
                if px[i] > maxR { maxR = px[i] }
            }
            return maxR
        }

        // Identical frames render uniform darkroom charcoal (R == 22); edited patch jumps to bright crimson/ivory (R > 220).
        #expect(maxRedChannel(sameDiff) <= 30)
        #expect(maxRedChannel(editDiff) >= 220)
    }

    @Test("Norouzi-Punjani-Fleet exact MIH table pruning finds every 4-bit and 5-bit neighbor regardless of error block layout")
    func norouziPunjaniFleetExactMIHPruningNeverMissesEdgeCase() {
        let base: UInt64 = 0xA5A5_5A5A_1234_5678
        // Distribute 4 errors (94%, r=4, m=4 -> pass1Tables=1) with 1 error in EVERY single 16-bit block (0,1,2,3):
        let err4: UInt64 = (1 << 3) | (1 << 20) | (1 << 37) | (1 << 55)
        // Distribute 5 errors (92%, r=5, m=4 -> pass1Tables=2) with 2 errors in block 0, 1 error in blocks 1, 2, 3:
        let err5Block0Heavy: UInt64 = (1 << 1) | (1 << 2) | (1 << 19) | (1 << 36) | (1 << 52)
        // Distribute 5 errors with 2 errors in block 1, 1 error in blocks 0, 2, 3:
        let err5Block1Heavy: UInt64 = (1 << 1) | (1 << 18) | (1 << 19) | (1 << 36) | (1 << 52)
        // Distribute 5 errors with 2 errors in block 3, 1 error in blocks 0, 1, 2:
        let err5Block3Heavy: UInt64 = (1 << 1) | (1 << 19) | (1 << 36) | (1 << 51) | (1 << 52)

        let items4: [(id: String, sig: ImageSignature)] = [
            ("base", ImageSignature(pHashes: [base], dHashes: [0], wHashes: [0], isCorrupt: false)),
            ("err4", ImageSignature(pHashes: [base ^ err4], dHashes: [0], wHashes: [0], isCorrupt: false)),
        ]
        let c94 = BKTreeClusterer.cluster(items: items4, algorithm: .pHash, minSimilarityPercent: 94, matchRotations: false)
        #expect(c94.count == 1 && Set(c94[0].memberIDs) == Set(["base", "err4"]))

        for (label, mask) in [("b0", err5Block0Heavy), ("b1", err5Block1Heavy), ("b3", err5Block3Heavy)] {
            let pair: [(id: String, sig: ImageSignature)] = [
                ("base", ImageSignature(pHashes: [base], dHashes: [0], wHashes: [0], isCorrupt: false)),
                (label, ImageSignature(pHashes: [base ^ mask], dHashes: [0], wHashes: [0], isCorrupt: false)),
            ]
            let c92 = BKTreeClusterer.cluster(items: pair, algorithm: .pHash, minSimilarityPercent: 92, matchRotations: false)
            #expect(c92.count == 1 && Set(c92[0].memberIDs) == Set(["base", label]), "Missed 5-bit neighbor for layout \(label)")
        }
    }

    @Test("HashCacheStore clearAll wipes all persisted rows and allows clean re-insertion")
    func hashCacheClearAllWipesRowsAndAllowsReinsertion() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("apd-clear-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try HashCacheStore(databaseURL: dir.appendingPathComponent("cache.sqlite"))
        let sig = ImageSignature(pHashes: [0x1234_5678_9ABC_DEF0], dHashes: [0x01], wHashes: [0x02], isCorrupt: false)
        try await store.upsert(
            assetID: "clear-me-1",
            modificationTimestamp: 1000.0,
            byteSize: 420_000,
            pixelWidth: 4032,
            pixelHeight: 3024,
            filename: "IMG_CLEAR.JPG",
            partialSHA256: "abc",
            fullSHA256: "def",
            signature: sig
        )
        let before = try await store.loadAll()
        #expect(before.count == 1)

        try await store.clearAll()
        let afterClear = try await store.loadAll()
        #expect(afterClear.isEmpty)

        try await store.upsert(
            assetID: "clear-me-2",
            modificationTimestamp: 2000.0,
            byteSize: 510_000,
            pixelWidth: 4032,
            pixelHeight: 3024,
            filename: "IMG_FRESH.JPG",
            partialSHA256: nil,
            fullSHA256: nil,
            signature: sig
        )
        let reloaded = try await store.loadAll()
        #expect(reloaded.count == 1)
        #expect(reloaded["clear-me-2"]?.filename == "IMG_FRESH.JPG")
        let st = await store.stats()
        #expect(st.rowCount == 1)
        #expect(st.diskBytes > 0)
    }

    @Test("HashCacheStore invalidates stale SHA-256 when byte_size changes under identical mod_timestamp")
    func hashCacheInvalidatesStaleSHAOnByteSizeChange() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("apd-size-inv-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try HashCacheStore(databaseURL: dir.appendingPathComponent("cache.sqlite"))
        let sig1 = ImageSignature(pHashes: [0x1111], dHashes: [0x2222], wHashes: [0x3333], isCorrupt: false)
        let sig2 = ImageSignature(pHashes: [0x4444], dHashes: [0x5555], wHashes: [0x6666], isCorrupt: false)

        try await store.upsert(
            assetID: "touch-preserved",
            modificationTimestamp: 1000.0,
            byteSize: 100_000,
            pixelWidth: 1000,
            pixelHeight: 800,
            filename: "A.JPG",
            partialSHA256: "old-partial",
            fullSHA256: "old-full",
            signature: sig1
        )
        // Re-save with IDENTICAL mod_timestamp but different byte_size and nil fullSHA256: old SHA must be cleared!
        try await store.upsert(
            assetID: "touch-preserved",
            modificationTimestamp: 1000.0,
            byteSize: 220_000,
            pixelWidth: 2000,
            pixelHeight: 1600,
            filename: "A.JPG",
            partialSHA256: nil,
            fullSHA256: nil,
            signature: sig2
        )

        let hit = try #require(try await store.lookup(assetID: "touch-preserved", modificationTimestamp: 1000.0, byteSize: 220_000))
        #expect(hit.fullSHA256 == nil)
        #expect(hit.partialSHA256 == nil)
        #expect(hit.pixelWidth == 2000)
        #expect(hit.signature == sig2)
    }

    @Test("PerceptualHasher focusSharpnessScore ranks crisp checkerboard edges sharply above smooth low-frequency blur")
    func focusSharpnessScoreSeparatesSharpFromBlurred() throws {
        func makeFrame(sharp: Bool) throws -> CGImage {
            let w = 128, h = 128
            let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            for y in 0..<h {
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    let v: UInt8
                    if sharp {
                        v = (((x / 4) + (y / 4)) % 2 == 0) ? 245 : 10
                    } else {
                        v = UInt8(120 + (x + y) / 16)
                    }
                    buf[i] = v; buf[i + 1] = v; buf[i + 2] = v; buf[i + 3] = 255
                }
            }
            let ctx = try #require(CGContext(
                data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ))
            return try #require(ctx.makeImage())
        }

        let sharpScore = PerceptualHasher.focusSharpnessScore(for: try makeFrame(sharp: true))
        let blurScore = PerceptualHasher.focusSharpnessScore(for: try makeFrame(sharp: false))
        #expect(sharpScore > blurScore * 100.0)
    }

    @Test("Exported CSV includes decision_reason column and HTML contact sheet includes offline Split-Wipe lightbox & tier bar")
    func exportedCSVAndHTMLIncludeDecisionReasonAndLightbox() throws {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let k = CandidateAsset(id: "k", filename: "K.DNG", pixelWidth: 4000, pixelHeight: 3000, byteSize: 20_000_000, creationDate: baseDate)
        let c = CandidateAsset(id: "c", filename: "C.JPG", pixelWidth: 2000, pixelHeight: 1500, byteSize: 1_500_000, creationDate: baseDate)
        let grp = DuplicateGroup(matchTier: .perceptualImage, similarityPercent: 95, assets: [k, c], keeperID: "k", stageIDs: ["c"])
        let report = DuplicateReportExporter.buildReport(
            groups: [grp], source: "Local Folder", algorithm: .pHash, similarityThresholdPercent: 92,
            matchRotations: true, protectFavorites: true, scannedAssetCount: 100
        )
        let csv = try #require(String(data: DuplicateReportExporter.encodeCSV(report), encoding: .utf8))
        #expect(csv.contains("decision_reason"))
        #expect(csv.contains("Substantially higher resolution (12 MP over 3.0 MP)"))

        let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let html = try #require(String(data: DuplicateReportExporter.encodeHTML(report, thumbnailsByAssetID: ["k": fakeJPEG, "c": fakeJPEG]), encoding: .utf8))
        #expect(html.contains("id=\"loupe-dialog\""))
        #expect(html.contains("Split-Wipe Loupe"))
        #expect(html.contains("tier-bar-wrap"))
        #expect(html.contains("Print / PDF"))
        #expect(html.contains("Content-Security-Policy"))
    }

    @Test("HashCacheStore pruneOrphanedPhotosRows removes deleted Photos rows while preserving local folder paths")
    func hashCachePrunesDeletedPhotosRowsPreservingLocalPaths() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("apd-prune-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try HashCacheStore(databaseURL: dir.appendingPathComponent("cache.sqlite"))
        let sig = ImageSignature(pHashes: [0xABCD], dHashes: [0x01], wHashes: [0x02], isCorrupt: false)

        try await store.upsert(assetID: "PHOTO-KEEP/L0/001", modificationTimestamp: 100, byteSize: 1000, partialSHA256: nil, fullSHA256: nil, signature: sig)
        try await store.upsert(assetID: "PHOTO-DELETED/L0/001", modificationTimestamp: 100, byteSize: 1000, partialSHA256: nil, fullSHA256: nil, signature: sig)
        try await store.upsert(assetID: "/Users/test/Photos/local.jpg", modificationTimestamp: 100, byteSize: 1000, partialSHA256: nil, fullSHA256: nil, signature: sig)

        let pruned = try await store.pruneOrphanedPhotosRows(keepingIDs: ["PHOTO-KEEP/L0/001"])
        #expect(pruned == 1)

        let rows = try await store.loadAll()
        #expect(rows["PHOTO-KEEP/L0/001"] != nil)
        #expect(rows["PHOTO-DELETED/L0/001"] == nil)
        #expect(rows["/Users/test/Photos/local.jpg"] != nil)
    }
}
