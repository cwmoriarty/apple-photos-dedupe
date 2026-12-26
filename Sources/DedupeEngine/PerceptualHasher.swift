import Accelerate
import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Metal
import Vision

public enum ExactHasher {
    private static let sliceBytes = 4096
    private static let streamChunkBytes = 65_536

    /// Computes a fast SHA-256 over file length + 4 KB head + 4 KB tail to filter size collisions before full read.
    public static func partialDigest(for url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let endOffset = try handle.seekToEnd()
        try handle.seek(toOffset: 0)

        var hasher = SHA256()
        var lenLE = endOffset.littleEndian
        withUnsafeBytes(of: &lenLE) { hasher.update(bufferPointer: $0) }

        let head = try handle.read(upToCount: sliceBytes) ?? Data()
        hasher.update(data: head)

        if endOffset > UInt64(sliceBytes) {
            let tailStart = endOffset > UInt64(sliceBytes * 2) ? (endOffset - UInt64(sliceBytes)) : UInt64(sliceBytes)
            try handle.seek(toOffset: tailStart)
            let tail = try handle.read(upToCount: sliceBytes) ?? Data()
            hasher.update(data: tail)
        }

        return hexString(hasher.finalize())
    }

    public static func partialDigest(data: Data) -> String {
        var hasher = SHA256()
        var lenLE = UInt64(data.count).littleEndian
        withUnsafeBytes(of: &lenLE) { hasher.update(bufferPointer: $0) }
        hasher.update(data: data.prefix(sliceBytes))
        if data.count > sliceBytes {
            let tailCount = min(sliceBytes, data.count - sliceBytes)
            hasher.update(data: data.suffix(tailCount))
        }
        return hexString(hasher.finalize())
    }

    /// Streams the file in 64 KB chunks to compute full SHA-256 with constant memory overhead.
    public static func fullSHA256(for url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: streamChunkBytes) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hexString(hasher.finalize())
    }

    public static func fullSHA256(data: Data) -> String {
        hexString(SHA256.hash(data: data))
    }

    private static func hexString(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

public enum PerceptualHasher {
    private static let gridSize = 32
    private static let calibratedGraySpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.genericGrayGamma2_2) ?? CGColorSpaceCreateDeviceGray()

    /// Top 8 rows (8 x 32) of the 32x32 orthonormal Type-II DCT basis.
    private static let dctBasisTop8: [Float] = {
        let n = gridSize
        var matrix = [Float](repeating: 0, count: 8 * n)
        let invN = 1.0 / Float(n)
        let scale0 = sqrt(invN)
        let scaleK = sqrt(2.0 * invN)
        for u in 0..<8 {
            let alpha = (u == 0) ? scale0 : scaleK
            for x in 0..<n {
                let angle = Float.pi * (2.0 * Float(x) + 1.0) * Float(u) / (2.0 * Float(n))
                matrix[u * n + x] = alpha * cos(angle)
            }
        }
        return matrix
    }()

    /// First 9 columns (32 x 9) of the transposed 32x32 Type-II DCT basis (covers u in 0..<8, v in 0..<9 including AC (0,8)).
    private static let dctBasisTransposedTop9: [Float] = {
        let n = gridSize
        var transposed = [Float](repeating: 0, count: n * 9)
        let invN = 1.0 / Float(n)
        let scale0 = sqrt(invN)
        let scaleK = sqrt(2.0 * invN)
        for v in 0..<9 {
            let alpha = (v == 0) ? scale0 : scaleK
            for y in 0..<n {
                let angle = Float.pi * (2.0 * Float(y) + 1.0) * Float(v) / (2.0 * Float(n))
                transposed[y * 9 + v] = alpha * cos(angle)
            }
        }
        return transposed
    }()

    private struct DHashSpan: Sendable {
        let startX: Int
        let endX: Int
        let weights: [Float]
        let invTotalWeight: Float
    }

    /// Precomputed 9 horizontal fractional box-integration spans mapping 32 columns onto 9 equal-area cells.
    private static let dHashXSpans: [DHashSpan] = {
        let n = gridSize
        let nFloat = Float(n)
        return (0..<9).map { rx in
            let fx0 = Float(rx) * nFloat / 9.0
            let fx1 = Float(rx + 1) * nFloat / 9.0
            let ix0 = Int(floor(fx0))
            let ix1 = min(n, Int(ceil(fx1)))
            var weights: [Float] = []
            var total: Float = 0
            for x in ix0..<ix1 {
                let overlap = max(0, min(fx1, Float(x + 1)) - max(fx0, Float(x)))
                weights.append(overlap)
                total += overlap
            }
            return DHashSpan(
                startX: ix0,
                endX: ix1,
                weights: weights,
                invTotalWeight: 1.0 / max(1e-6, total * 4.0)
            )
        }
    }()

    /// Reads EXIF-normalized pixel dimensions from image headers without decoding pixel payloads.
    public static func readImageDimensions(at url: URL) -> (width: Int, height: Int) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) >= 1
        else {
            return (0, 0)
        }
        return extractOrientedDimensions(from: source)
    }

    private static func extractOrientedDimensions(from source: CGImageSource) -> (width: Int, height: Int) {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return (0, 0)
        }
        let rawW = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let rawH = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let topOrientation = props[kCGImagePropertyOrientation] as? Int
        let tiffOrientation = (props[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFOrientation] as? Int
        let orientation = topOrientation ?? tiffOrientation ?? 1
        if (5...8).contains(orientation) {
            return (rawH, rawW)
        }
        return (rawW, rawH)
    }

    /// Bounded EXIF-normalized decode via ImageIO (max 512 px) + corrupt guard + perceptual hashes.
    public static func analyzeImageData(_ data: Data, computeVisionPrint: Bool = false) -> ImageSignature {
        guard data.count >= 16,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) >= 1
        else {
            return .corrupt
        }

        let decodeMaxPx = computeVisionPrint ? 512 : 256
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: decodeMaxPx,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              cgImage.width >= 2,
              cgImage.height >= 2
        else {
            return .corrupt
        }

        return analyzeCGImage(cgImage, computeVisionPrint: computeVisionPrint)
    }

    public static func analyzeImageFile(at url: URL, computeVisionPrint: Bool = false) -> (signature: ImageSignature, pixelWidth: Int, pixelHeight: Int) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) >= 1
        else {
            return (.corrupt, 0, 0)
        }

        let dims = extractOrientedDimensions(from: source)
        var width = dims.width
        var height = dims.height

        let decodeMaxPx = computeVisionPrint ? 512 : 256
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: decodeMaxPx,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              cgImage.width >= 2,
              cgImage.height >= 2
        else {
            return (.corrupt, width, height)
        }

        if width == 0 || height == 0 {
            width = cgImage.width
            height = cgImage.height
        }

        let sig = analyzeCGImage(cgImage, computeVisionPrint: computeVisionPrint)
        return (sig, width, height)
    }

    public static func extractVisionPrints(for url: URL) -> [Data] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) >= 1
        else {
            return []
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return []
        }
        return extractVisionFeaturePrints(cgImage)
    }

    public static func extractVisionPrints(for cgImage: CGImage) -> [Data] {
        extractVisionFeaturePrints(cgImage)
    }

    public static func analyzeCGImage(_ cgImage: CGImage, computeVisionPrint: Bool = false) -> ImageSignature {
        guard let baseGrid = rasterizeGrayscale32x32(cgImage) else {
            return .corrupt
        }

        let grids = dihedralRotations32x32(baseGrid)
        let pHashes = grids.map { computePHash64(grid32: $0) }
        let dHashes = grids.map { computeDHash64(grid32: $0) }
        let wHashes = grids.map { computeWHash64(grid32: $0) }

        let visionPrints = computeVisionPrint ? extractVisionFeaturePrints(cgImage) : []

        return ImageSignature(
            pHashes: pHashes,
            dHashes: dHashes,
            wHashes: wHashes,
            visionPrints: visionPrints,
            isCorrupt: false
        )
    }

    public static func similarityPercent(
        _ lhs: ImageSignature,
        _ rhs: ImageSignature,
        algorithm: PerceptualAlgorithm,
        matchRotations: Bool
    ) -> Int {
        if !lhs.videoRotationalFrameHashes.isEmpty && !rhs.videoRotationalFrameHashes.isEmpty {
            return videoFrameSimilarity(
                lhs.videoRotationalFrameHashes,
                rhs.videoRotationalFrameHashes,
                matchRotations: matchRotations
            )
        }

        if algorithm == .visionFeaturePrint {
            guard !lhs.visionPrints.isEmpty, !rhs.visionPrints.isEmpty else {
                return 0
            }
            let l0 = lhs.visionPrints[0]
            let r0 = rhs.visionPrints[0]
            if !matchRotations {
                return visionSimilarityPercent(l0, r0) ?? 0
            }
            var best = 0
            for rVec in rhs.visionPrints {
                if let sim = visionSimilarityPercent(l0, rVec), sim > best {
                    best = sim
                }
            }
            for lVec in lhs.visionPrints {
                if let sim = visionSimilarityPercent(r0, lVec), sim > best {
                    best = sim
                }
            }
            return best
        }

        let lHashes: [UInt64]
        let rHashes: [UInt64]
        switch algorithm {
        case .pHash, .visionFeaturePrint:
            lHashes = lhs.pHashes
            rHashes = rhs.pHashes
        case .dHash:
            lHashes = lhs.dHashes
            rHashes = rhs.dHashes
        case .wHash:
            lHashes = lhs.wHashes
            rHashes = rhs.wHashes
        }

        guard let l0 = lHashes.first, let r0 = rHashes.first else { return 0 }
        if !matchRotations {
            let d = (l0 ^ r0).nonzeroBitCount
            return Int(((64.0 - Double(d)) / 64.0 * 100.0).rounded())
        }

        var bestDist = 64
        for rh in rHashes {
            let d = (l0 ^ rh).nonzeroBitCount
            if d < bestDist { bestDist = d }
        }
        for lh in lHashes {
            let d = (r0 ^ lh).nonzeroBitCount
            if d < bestDist { bestDist = d }
        }
        return Int(((64.0 - Double(bestDist)) / 64.0 * 100.0).rounded())
    }

    // MARK: - Internal DSP / Wavelet / Vision kernels

    private static func rasterizeGrayscale32x32(_ cgImage: CGImage) -> [Float]? {
        let n = gridSize
        var pixels = [UInt8](repeating: 0, count: n * n)
        guard let ctx = CGContext(
            data: &pixels,
            width: n,
            height: n,
            bitsPerComponent: 8,
            bytesPerRow: n,
            space: calibratedGraySpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: n, height: n))

        var floats = [Float](repeating: 0, count: n * n)
        vDSP_vfltu8(pixels, 1, &floats, 1, vDSP_Length(n * n))
        return floats
    }

    /// Detects featureless solid-color grids (dynamic range < 2.0/255) and returns a deterministic quantized
    /// luminance hash so pure black and pure white frames never collapse onto 0x0000_0000_0000_0000.
    private static func flatSolidColorHash64(grid32: [Float], salt: UInt64) -> UInt64? {
        var minVal: Float = 0
        var maxVal: Float = 0
        vDSP_minv(grid32, 1, &minVal, vDSP_Length(grid32.count))
        vDSP_maxv(grid32, 1, &maxVal, vDSP_Length(grid32.count))
        guard (maxVal - minVal) < 2.0 else { return nil }

        var mean: Float = 0
        vDSP_meanv(grid32, 1, &mean, vDSP_Length(grid32.count))
        let clamped = max(0.0, min(255.0, mean))
        let bucket = UInt64(min(15, Int(clamped / 16.0)))
        var z = (bucket &+ 1) &* 0x9E37_79B9_7F4A_7C15 ^ salt
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    private static func dihedralRotations32x32(_ g0: [Float]) -> [[Float]] {
        let n = gridSize
        var g90 = [Float](repeating: 0, count: n * n)
        var g180 = [Float](repeating: 0, count: n * n)
        var g270 = [Float](repeating: 0, count: n * n)

        for r in 0..<n {
            for c in 0..<n {
                let v = g0[r * n + c]
                g90[c * n + (n - 1 - r)] = v
                g180[(n - 1 - r) * n + (n - 1 - c)] = v
                g270[(n - 1 - c) * n + r] = v
            }
        }
        return [g0, g90, g180, g270]
    }

    /// 64-bit 2D Type-II DCT perceptual hash over 64 pure AC coefficients (excluding DC [0,0]).
    /// Uses truncated (8x32) * (32x32) * (32x9) vDSP multiplication (6.24x fewer FLOPs, bit-identical AC output).
    internal static func computePHash64(grid32: [Float]) -> UInt64 {
        if let flatHash = flatSolidColorHash64(grid32: grid32, salt: 0x5048_4153_485F_3031) {
            return flatHash
        }
        let n = gridSize
        var temp = [Float](repeating: 0, count: 8 * n)
        var dct = [Float](repeating: 0, count: 8 * 9)

        vDSP_mmul(dctBasisTop8, 1, grid32, 1, &temp, 1, 8, vDSP_Length(n), vDSP_Length(n))
        vDSP_mmul(temp, 1, dctBasisTransposedTop9, 1, &dct, 1, 8, 9, vDSP_Length(n))

        var ac = [Float]()
        ac.reserveCapacity(64)
        for u in 0..<8 {
            let rowBase = u * 9
            for v in 0..<8 {
                if u == 0 && v == 0 { continue }
                ac.append(dct[rowBase + v])
            }
        }
        // Include (0, 8) as the 64th pure AC coefficient so DC [0,0] never enters the 64-bit digest.
        ac.append(dct[8])

        var sortedAC = ac
        sortedAC.sort()
        let median = 0.5 * (sortedAC[31] + sortedAC[32])

        var bits: UInt64 = 0
        for i in 0..<64 where ac[i] > median {
            bits |= (UInt64(1) << UInt64(i))
        }
        return bits
    }

    /// 64-bit horizontal gradient hash downsampled onto 9x8 cells using precomputed fractional box integration.
    internal static func computeDHash64(grid32: [Float]) -> UInt64 {
        if let flatHash = flatSolidColorHash64(grid32: grid32, salt: 0x4448_4153_485F_3031) {
            return flatHash
        }
        let n = gridSize
        var grid9x8 = [Float](repeating: 0, count: 9 * 8)

        for ry in 0..<8 {
            let y0 = ry * 4
            let y1 = y0 + 4
            for rx in 0..<9 {
                let span = dHashXSpans[rx]
                var weightedSum: Float = 0
                for y in y0..<y1 {
                    let rowBase = y * n
                    var wIdx = 0
                    for x in span.startX..<span.endX {
                        weightedSum += grid32[rowBase + x] * span.weights[wIdx]
                        wIdx += 1
                    }
                }
                grid9x8[ry * 9 + rx] = weightedSum * span.invTotalWeight
            }
        }

        var bits: UInt64 = 0
        var bitIndex: UInt64 = 0
        for ry in 0..<8 {
            let rowBase = ry * 9
            for rx in 0..<8 {
                if (grid9x8[rowBase + rx] - grid9x8[rowBase + rx + 1]) > 0.25 {
                    bits |= (UInt64(1) << bitIndex)
                }
                bitIndex += 1
            }
        }
        return bits
    }

    /// 64-bit 2D Haar wavelet hash (2 decomposition levels: 32x32 -> 16x16 -> 8x8 LL approximation subband).
    internal static func computeWHash64(grid32: [Float]) -> UInt64 {
        if let flatHash = flatSolidColorHash64(grid32: grid32, salt: 0x5748_4153_485F_3031) {
            return flatHash
        }
        func haarStep2D(_ input: [Float], size: Int) -> [Float] {
            let half = size / 2
            var rowPass = [Float](repeating: 0, count: size * half)
            for r in 0..<size {
                for c in 0..<half {
                    rowPass[r * half + c] = 0.5 * (input[r * size + (2 * c)] + input[r * size + (2 * c + 1)])
                }
            }
            var ll = [Float](repeating: 0, count: half * half)
            for r in 0..<half {
                for c in 0..<half {
                    ll[r * half + c] = 0.5 * (rowPass[(2 * r) * half + c] + rowPass[(2 * r + 1) * half + c])
                }
            }
            return ll
        }

        let ll16 = haarStep2D(grid32, size: 32)
        let ll8 = haarStep2D(ll16, size: 16)

        var sorted = ll8
        sorted.sort()
        let median = 0.5 * (sorted[31] + sorted[32])

        var bits: UInt64 = 0
        for i in 0..<64 where ll8[i] > median {
            bits |= (UInt64(1) << UInt64(i))
        }
        return bits
    }

    private static func extractVisionFeaturePrints(_ cgImage: CGImage) -> [Data] {
        let orientations: [CGImagePropertyOrientation] = [.up, .right, .down, .left]
        var prints: [Data] = []
        prints.reserveCapacity(4)
        for orientation in orientations {
            if Task.isCancelled { return [] }
            if let data = extractSingleVisionFeaturePrint(cgImage, orientation: orientation) {
                prints.append(data)
            }
        }
        return prints
    }

    private static let hasHardwareMetalDevice: Bool = (MTLCreateSystemDefaultDevice() != nil)

    private static func extractSingleVisionFeaturePrint(
        _ cgImage: CGImage,
        orientation: CGImagePropertyOrientation
    ) -> Data? {
        let request = VNGenerateImageFeaturePrintRequest()
        if !hasHardwareMetalDevice, let stageMap = try? request.supportedComputeStageDevices {
            for (stage, devices) in stageMap {
                if let cpu = devices.first(where: {
                    if case .cpu = $0 { return true }
                    return false
                }) {
                    request.setComputeDevice(cpu, for: stage)
                }
            }
        }
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation, options: [:])
        do {
            try handler.perform([request])
            guard let obs = request.results?.first, obs.elementCount > 0 else { return nil }
            var floats = [Float](repeating: 0, count: obs.elementCount)
            if obs.elementType == .float {
                obs.data.withUnsafeBytes { raw in
                    guard let base = raw.bindMemory(to: Float.self).baseAddress else { return }
                    floats.withUnsafeMutableBufferPointer { dst in
                        dst.baseAddress?.update(from: base, count: min(obs.elementCount, raw.count / MemoryLayout<Float>.size))
                    }
                }
            } else if obs.elementType == .double {
                obs.data.withUnsafeBytes { raw in
                    let doubles = raw.bindMemory(to: Double.self)
                    for i in 0..<min(obs.elementCount, doubles.count) {
                        floats[i] = Float(doubles[i])
                    }
                }
            } else {
                return nil
            }
            var sumSq: Float = 0
            vDSP_svesq(floats, 1, &sumSq, vDSP_Length(floats.count))
            let norm = sqrt(sumSq)
            guard norm > 1e-9 else { return nil }
            var invNorm = 1.0 / norm
            vDSP_vsmul(floats, 1, &invNorm, &floats, 1, vDSP_Length(floats.count))
            return floats.withUnsafeBufferPointer { Data(buffer: $0) }
        } catch {
            return nil
        }
    }

    private static func visionSimilarityPercent(_ lhsData: Data, _ rhsData: Data) -> Int? {
        let floatSize = MemoryLayout<Float>.size
        let count = min(lhsData.count, rhsData.count) / floatSize
        guard count > 0, lhsData.count == rhsData.count else { return nil }

        var dot: Float = 0
        lhsData.withUnsafeBytes { lRaw in
            rhsData.withUnsafeBytes { rRaw in
                guard let lPtr = lRaw.bindMemory(to: Float.self).baseAddress,
                      let rPtr = rRaw.bindMemory(to: Float.self).baseAddress
                else { return }
                vDSP_dotpr(lPtr, 1, rPtr, 1, &dot, vDSP_Length(count))
            }
        }
        let clamped = max(0.0, min(1.0, Double(dot)))
        return Int((clamped * 100.0).rounded())
    }

    private static func videoFrameSimilarity(
        _ lhsFrames: [[UInt64]],
        _ rhsFrames: [[UInt64]],
        matchRotations: Bool
    ) -> Int {
        let count = min(lhsFrames.count, rhsFrames.count)
        guard count > 0 else { return 0 }
        let maxBits = count * 64

        func bestBitDistance(canonical: [[UInt64]], rotated: [[UInt64]]) -> Int {
            let maxRot = matchRotations ? 4 : 1
            var bestTotalBits = maxBits
            for rot in 0..<maxRot {
                var totalBits = 0
                var valid = true
                for i in 0..<count {
                    guard let c0 = canonical[i].first else {
                        valid = false
                        break
                    }
                    let rList = rotated[i]
                    let rVal = rot < rList.count ? rList[rot] : (rList.first ?? c0)
                    if rot >= rList.count && rot > 0 {
                        valid = false
                        break
                    }
                    totalBits += (c0 ^ rVal).nonzeroBitCount
                }
                if valid && totalBits < bestTotalBits {
                    bestTotalBits = totalBits
                }
            }
            return bestTotalBits
        }

        let d1 = bestBitDistance(canonical: lhsFrames, rotated: rhsFrames)
        let d2 = matchRotations ? bestBitDistance(canonical: rhsFrames, rotated: lhsFrames) : d1
        let bestBits = min(d1, d2)
        return Int(((Double(maxBits - bestBits) / Double(maxBits)) * 100.0).rounded())
    }
}

public enum VideoKeyframeHasher {
    private static let sampleFractions: [Double] = [0.15, 0.50, 0.85]

    public static func analyzeVideo(at url: URL) async -> (signature: ImageSignature, duration: TimeInterval, width: Int, height: Int) {
        let asset = AVURLAsset(url: url)
        return await analyzeAVAsset(asset)
    }

    public static func analyzeAVAsset(_ asset: AVAsset) async -> (signature: ImageSignature, duration: TimeInterval, width: Int, height: Int) {
        do {
            let durationCM = try await asset.load(.duration)
            let seconds = max(0, CMTimeGetSeconds(durationCM))
            guard seconds.isFinite, seconds > 0.05 else {
                return (.corrupt, 0, 0, 0)
            }

            var width = 0
            var height = 0
            if let track = try await asset.loadTracks(withMediaType: .video).first {
                let size = try await track.load(.naturalSize)
                let transform = try await track.load(.preferredTransform)
                let transformed = size.applying(transform)
                width = Int(abs(transformed.width).rounded())
                height = Int(abs(transformed.height).rounded())
            }

            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 512, height: 512)

            var frameHashes = [UInt64]()
            var rotationalFrameHashes = [[UInt64]]()
            var primarySig: ImageSignature?

            for frac in sampleFractions {
                if Task.isCancelled { return (.skippedICloud, seconds, width, height) }
                let time = CMTime(seconds: seconds * frac, preferredTimescale: 600)
                if let (cgImage, _) = try? await generator.image(at: time) {
                    let sig = PerceptualHasher.analyzeCGImage(cgImage, computeVisionPrint: false)
                    if !sig.isCorrupt, let h = sig.pHashes.first {
                        frameHashes.append(h)
                        rotationalFrameHashes.append(sig.pHashes)
                        if primarySig == nil { primarySig = sig }
                    }
                }
            }

            guard !frameHashes.isEmpty, let base = primarySig else {
                return (.corrupt, seconds, width, height)
            }

            let combined = ImageSignature(
                pHashes: base.pHashes,
                dHashes: base.dHashes,
                wHashes: base.wHashes,
                visionPrints: [],
                videoFrameHashes: frameHashes,
                videoRotationalFrameHashes: rotationalFrameHashes,
                isCorrupt: false
            )
            return (combined, seconds, width, height)
        } catch {
            return (.corrupt, 0, 0, 0)
        }
    }
}
