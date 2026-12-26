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

    /// Bounded EXIF-normalized decode via ImageIO + corrupt guard + perceptual hashes.
    public static func analyzeImageData(_ data: Data, computeVisionPrint: Bool = false) -> ImageSignature {
        guard data.count >= 16,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) >= 1
        else {
            return .corrupt
        }

        let decodeMaxPx = computeVisionPrint ? 512 : 128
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

    /// Fast local file analyzer: uses embedded EXIF thumbnail when available (>= 48 px) for 20x-50x faster
    /// RAW/HEIC/JPEG sweeps, falling back to bounded full-image decode when absent or when Vision prints are requested.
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

        var cgImage: CGImage?
        if !computeVisionPrint {
            // Fast path: read embedded EXIF thumbnail directly without decompressing 12MP-48MP sensor payloads.
            let embeddedOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 128,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            if let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, embeddedOpts as CFDictionary),
               min(thumb.width, thumb.height) >= 48
            {
                cgImage = thumb
            }
        }

        if cgImage == nil {
            let decodeMaxPx = computeVisionPrint ? 512 : 128
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: decodeMaxPx,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }

        guard let decoded = cgImage,
              decoded.width >= 2,
              decoded.height >= 2
        else {
            return (.corrupt, width, height)
        }

        if width == 0 || height == 0 {
            width = decoded.width
            height = decoded.height
        }

        let sig = analyzeCGImage(decoded, computeVisionPrint: computeVisionPrint)
        return (sig, width, height)
    }

    /// Forces full primary image decode (ignoring embedded EXIF thumbnails) to verify decode health on duplicate candidates.
    public static func verifyImageFileReadable(at url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) >= 1
        else {
            return false
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 64,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return false
        }
        return cg.width >= 2 && cg.height >= 2
    }

    /// Renders an amplified pixel difference map comparing `keeper` and `candidate` for optical Loupe inspection.
    public static func renderDifferenceCGImage(
        keeper: CGImage,
        candidate: CGImage,
        maxDimension: Int = 1200
    ) -> CGImage? {
        let kw = max(1, keeper.width)
        let kh = max(1, keeper.height)
        let scale = min(1.0, Double(maxDimension) / Double(max(kw, kh)))
        let w = max(2, Int((Double(kw) * scale).rounded()))
        let h = max(2, Int((Double(kh) * scale).rounded()))
        let bytesPerRow = w * 4
        let byteCount = bytesPerRow * h
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        var bufA = [UInt8](repeating: 0, count: byteCount)
        var bufB = [UInt8](repeating: 0, count: byteCount)

        guard let ctxA = CGContext(data: &bufA, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: srgb, bitmapInfo: bitmapInfo),
              let ctxB = CGContext(data: &bufB, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: srgb, bitmapInfo: bitmapInfo)
        else {
            return nil
        }
        ctxA.interpolationQuality = .high
        ctxB.interpolationQuality = .high
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        ctxA.draw(keeper, in: rect)
        ctxB.draw(candidate, in: rect)

        var out = [UInt8](repeating: 255, count: byteCount)
        bufA.withUnsafeBufferPointer { aPtr in
            bufB.withUnsafeBufferPointer { bPtr in
                out.withUnsafeMutableBufferPointer { oPtr in
                    guard let a = aPtr.baseAddress, let b = bPtr.baseAddress, let o = oPtr.baseAddress else { return }
                    var i = 0
                    while i < byteCount {
                        let dr = abs(Int(a[i]) - Int(b[i]))
                        let dg = abs(Int(a[i &+ 1]) - Int(b[i &+ 1]))
                        let db = abs(Int(a[i &+ 2]) - Int(b[i &+ 2]))
                        let rawDelta = max(dr, max(dg, db))
                        let amp = min(255, rawDelta &* 4)
                        if amp < 12 {
                            // Darkroom charcoal neutral for near-identical pixels.
                            o[i] = 22
                            o[i &+ 1] = 21
                            o[i &+ 2] = 19
                        } else if amp < 128 {
                            // Warm gold archival highlight for subtle recompression / noise shifts.
                            let t = amp - 12
                            o[i] = UInt8(min(255, 45 + (t * 170) / 116))
                            o[i &+ 1] = UInt8(min(255, 38 + (t * 118) / 116))
                            o[i &+ 2] = UInt8(min(255, 22 + (t * 28) / 116))
                        } else {
                            // High-visibility vermilion-to-ivory for visible crops, edits, or motion.
                            let t = amp - 128
                            o[i] = UInt8(min(255, 224 + (t * 31) / 127))
                            o[i &+ 1] = UInt8(min(255, 72 + (t * 170) / 127))
                            o[i &+ 2] = UInt8(min(255, 48 + (t * 176) / 127))
                        }
                        o[i &+ 3] = 255
                        i &+= 4
                    }
                }
            }
        }

        let outData = Data(out)
        guard let provider = CGDataProvider(data: outData as CFData) else { return nil }
        return CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: srgb,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    /// Computes a normalized 3x3 Laplacian focus-sharpness score (higher = crisper micro-contrast & focus)
    /// over a bounded 512px luminance grid in < 0.5 ms for optical Loupe comparison.
    public static func focusSharpnessScore(for cgImage: CGImage, maxDimension: Int = 512) -> Double {
        let srcW = max(1, cgImage.width)
        let srcH = max(1, cgImage.height)
        let scale = min(1.0, Double(maxDimension) / Double(max(srcW, srcH)))
        let w = max(4, Int((Double(srcW) * scale).rounded()))
        let h = max(4, Int((Double(srcH) * scale).rounded()))
        let count = w * h

        var pixels = [UInt8](repeating: 0, count: count)
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w,
            space: calibratedGraySpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return 0
        }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        var sum: Double = 0
        var sumSq: Double = 0
        let interiorCount = (w - 2) * (h - 2)
        guard interiorCount > 0 else { return 0 }

        pixels.withUnsafeBufferPointer { buf in
            guard let p = buf.baseAddress else { return }
            var y = 1
            while y < h - 1 {
                let row = y * w
                let up = row - w
                let dn = row + w
                var x = 1
                while x < w - 1 {
                    let lap = Double(
                        Int(p[up + x]) + Int(p[dn + x]) + Int(p[row + x - 1]) + Int(p[row + x + 1])
                            - 4 * Int(p[row + x])
                    )
                    sum += lap
                    sumSq += lap * lap
                    x &+= 1
                }
                y &+= 1
            }
        }
        let inv = 1.0 / Double(interiorCount)
        let mean = sum * inv
        return max(0, sumSq * inv - mean * mean)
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
        // Single zero-allocation L1-resident scratch slab for grayscale rasterization, 4 dihedral rotations,
        // DCT, dHash, and Haar wavelet passes (eliminates ~30 heap array malloc/free calls per photo).
        let n = gridSize
        let gridElems = n * n // 1024
        var pTuple = SIMD4<UInt64>.zero
        var dTuple = SIMD4<UInt64>.zero
        var wTuple = SIMD4<UInt64>.zero

        let ok: Bool = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: gridElems) { pixBuf in
            guard let pixBase = pixBuf.baseAddress else { return false }
            pixBuf.initialize(repeating: 0)
            guard let ctx = CGContext(
                data: pixBase,
                width: n,
                height: n,
                bitsPerComponent: 8,
                bytesPerRow: n,
                space: calibratedGraySpace,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else {
                return false
            }
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: n, height: n))

            // Slab layout (total 4,864 Floats = 19.4 KB):
            // 0..<4096: g0, g90, g180, g270 (4 x 1024)
            // 4096..<4352: temp (8 x 32 = 256)
            // 4352..<4424: dct / grid9x8 (72)
            // 4424..<4488: ac / ll8 (64)
            // 4488..<4552: work64 (64)
            // 4552..<4808: ll16 (256)
            return withUnsafeTemporaryAllocation(of: Float.self, capacity: 4_864) { slab in
                guard let base = slab.baseAddress else { return false }
                let g0 = base
                let g90 = base.advanced(by: 1024)
                let g180 = base.advanced(by: 2048)
                let g270 = base.advanced(by: 3072)
                let temp = base.advanced(by: 4096)
                let dctOr9x8 = base.advanced(by: 4352)
                let acOrLL8 = base.advanced(by: 4424)
                let work64 = base.advanced(by: 4488)
                let ll16 = base.advanced(by: 4552)

                vDSP_vfltu8(pixBase, 1, g0, 1, vDSP_Length(gridElems))

                // Fast flat-solid-frame check once across g0 (identical across all 4 dihedral rotations).
                var minVal: Float = 0
                var maxVal: Float = 0
                vDSP_minv(g0, 1, &minVal, vDSP_Length(gridElems))
                vDSP_maxv(g0, 1, &maxVal, vDSP_Length(gridElems))
                if (maxVal - minVal) < 2.0 {
                    var mean: Float = 0
                    vDSP_meanv(g0, 1, &mean, vDSP_Length(gridElems))
                    let pFlat = quantizeFlatLuminance(mean: mean, salt: 0x5048_4153_485F_3031)
                    let dFlat = quantizeFlatLuminance(mean: mean, salt: 0x4448_4153_485F_3031)
                    let wFlat = quantizeFlatLuminance(mean: mean, salt: 0x5748_4153_485F_3031)
                    pTuple = SIMD4<UInt64>(repeating: pFlat)
                    dTuple = SIMD4<UInt64>(repeating: dFlat)
                    wTuple = SIMD4<UInt64>(repeating: wFlat)
                    return true
                }

                // Populate 90/180/270 rotations in-place without heap allocation.
                for r in 0..<n {
                    let rowBase = r * n
                    let invR = n - 1 - r
                    let invRowBase = invR * n
                    for c in 0..<n {
                        let v = g0[rowBase &+ c]
                        g90[c * n &+ invR] = v
                        g180[invRowBase &+ (n - 1 - c)] = v
                        g270[(n - 1 - c) * n &+ r] = v
                    }
                }

                let grids = (UnsafePointer(g0), UnsafePointer(g90), UnsafePointer(g180), UnsafePointer(g270))
                for rot in 0..<4 {
                    let gPtr: UnsafePointer<Float>
                    switch rot {
                    case 0: gPtr = grids.0
                    case 1: gPtr = grids.1
                    case 2: gPtr = grids.2
                    default: gPtr = grids.3
                    }
                    pTuple[rot] = computePHash64Pointer(grid32: gPtr, temp: temp, dct: dctOr9x8, ac: acOrLL8, work64: work64)
                    dTuple[rot] = computeDHash64Pointer(grid32: gPtr, grid9x8: dctOr9x8)
                    wTuple[rot] = computeWHash64Pointer(grid32: gPtr, ll16: ll16, ll8: acOrLL8, work64: work64)
                }
                return true
            }
        }

        guard ok else { return .corrupt }
        let visionPrints = computeVisionPrint ? extractVisionFeaturePrints(cgImage) : []
        return ImageSignature(
            pTuple: pTuple,
            pCount: 4,
            dTuple: dTuple,
            dCount: 4,
            wTuple: wTuple,
            wCount: 4,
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

        let (lTuple, lCount) = lhs.hashTuple(for: algorithm)
        let (rTuple, rCount) = rhs.hashTuple(for: algorithm)
        guard lCount > 0, rCount > 0 else { return 0 }
        let l0 = lTuple[0]
        let r0 = rTuple[0]
        if !matchRotations {
            let d = (l0 ^ r0).nonzeroBitCount
            return Int(((64.0 - Double(d)) / 64.0 * 100.0).rounded())
        }

        var bestDist = (l0 ^ r0).nonzeroBitCount
        if rCount > 1 {
            let d = (l0 ^ rTuple[1]).nonzeroBitCount; if d < bestDist { bestDist = d }
        }
        if rCount > 2 {
            let d = (l0 ^ rTuple[2]).nonzeroBitCount; if d < bestDist { bestDist = d }
        }
        if rCount > 3 {
            let d = (l0 ^ rTuple[3]).nonzeroBitCount; if d < bestDist { bestDist = d }
        }
        if lCount > 1 {
            let d = (r0 ^ lTuple[1]).nonzeroBitCount; if d < bestDist { bestDist = d }
        }
        if lCount > 2 {
            let d = (r0 ^ lTuple[2]).nonzeroBitCount; if d < bestDist { bestDist = d }
        }
        if lCount > 3 {
            let d = (r0 ^ lTuple[3]).nonzeroBitCount; if d < bestDist { bestDist = d }
        }
        return Int(((64.0 - Double(bestDist)) / 64.0 * 100.0).rounded())
    }

    // MARK: - Internal DSP / Wavelet / Vision kernels

    @inline(__always)
    private static func quantizeFlatLuminance(mean: Float, salt: UInt64) -> UInt64 {
        let clamped = max(0.0, min(255.0, mean))
        let bucket = UInt64(min(15, Int(clamped / 16.0)))
        var z = (bucket &+ 1) &* 0x9E37_79B9_7F4A_7C15 ^ salt
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Detects featureless solid-color grids (dynamic range < 2.0/255) and returns a deterministic quantized
    /// luminance hash so pure black and pure white frames never collapse onto 0x0000_0000_0000_0000.
    private static func flatSolidColorHash64(grid32: UnsafePointer<Float>, count: Int, salt: UInt64) -> UInt64? {
        var minVal: Float = 0
        var maxVal: Float = 0
        vDSP_minv(grid32, 1, &minVal, vDSP_Length(count))
        vDSP_maxv(grid32, 1, &maxVal, vDSP_Length(count))
        guard (maxVal - minVal) < 2.0 else { return nil }
        var mean: Float = 0
        vDSP_meanv(grid32, 1, &mean, vDSP_Length(count))
        return quantizeFlatLuminance(mean: mean, salt: salt)
    }

    /// In-place O(N) Hoare quickselect median of 64 floats (bit-identical to `0.5 * (sorted[31] + sorted[32])`).
    @inline(__always)
    private static func median64InPlace(_ a: UnsafeMutablePointer<Float>) -> Float {
        var lo = 0
        var hi = 63
        let target = 31
        while lo < hi {
            let mid = (lo &+ hi) >> 1
            // Median-of-three pivot selection prevents worst-case partitions on structured frequency arrays.
            if a[mid] < a[lo] { let t = a[lo]; a[lo] = a[mid]; a[mid] = t }
            if a[hi] < a[lo] { let t = a[lo]; a[lo] = a[hi]; a[hi] = t }
            if a[mid] < a[hi] { let t = a[mid]; a[mid] = a[hi]; a[hi] = t }
            let pivot = a[hi]
            var i = lo
            var j = lo
            while j < hi {
                if a[j] <= pivot {
                    let t = a[i]; a[i] = a[j]; a[j] = t
                    i &+= 1
                }
                j &+= 1
            }
            let t = a[i]; a[i] = a[hi]; a[hi] = t
            if i == target {
                break
            } else if i < target {
                lo = i &+ 1
            } else {
                hi = i &- 1
            }
        }
        let v31 = a[31]
        var v32 = a[32]
        var k = 33
        while k < 64 {
            let v = a[k]
            if v < v32 { v32 = v }
            k &+= 1
        }
        return 0.5 * (v31 + v32)
    }

    @inline(__always)
    private static func computePHash64Pointer(
        grid32: UnsafePointer<Float>,
        temp: UnsafeMutablePointer<Float>,
        dct: UnsafeMutablePointer<Float>,
        ac: UnsafeMutablePointer<Float>,
        work64: UnsafeMutablePointer<Float>
    ) -> UInt64 {
        let n = vDSP_Length(gridSize)
        vDSP_mmul(dctBasisTop8, 1, grid32, 1, temp, 1, 8, n, n)
        vDSP_mmul(temp, 1, dctBasisTransposedTop9, 1, dct, 1, 8, 9, n)

        var idx = 0
        for u in 0..<8 {
            let rowBase = u * 9
            let startV = (u == 0) ? 1 : 0
            for v in startV..<8 {
                let val = dct[rowBase &+ v]
                ac[idx] = val
                work64[idx] = val
                idx &+= 1
            }
        }
        let c08 = dct[8]
        ac[63] = c08
        work64[63] = c08

        let median = median64InPlace(work64)
        var bits: UInt64 = 0
        var i = 0
        while i < 64 {
            if ac[i] > median {
                bits |= (UInt64(1) << UInt64(i))
            }
            i &+= 1
        }
        return bits
    }

    @inline(__always)
    private static func computeDHash64Pointer(
        grid32: UnsafePointer<Float>,
        grid9x8: UnsafeMutablePointer<Float>
    ) -> UInt64 {
        let n = gridSize
        for ry in 0..<8 {
            let y0 = ry * 4
            let y1 = y0 + 4
            let dstRow = ry * 9
            for rx in 0..<9 {
                let span = dHashXSpans[rx]
                var weightedSum: Float = 0
                for y in y0..<y1 {
                    let rowBase = y * n
                    var wIdx = 0
                    for x in span.startX..<span.endX {
                        weightedSum += grid32[rowBase &+ x] * span.weights[wIdx]
                        wIdx &+= 1
                    }
                }
                grid9x8[dstRow &+ rx] = weightedSum * span.invTotalWeight
            }
        }

        var bits: UInt64 = 0
        var bitIndex: UInt64 = 0
        for ry in 0..<8 {
            let rowBase = ry * 9
            for rx in 0..<8 {
                if (grid9x8[rowBase &+ rx] - grid9x8[rowBase &+ rx &+ 1]) > 0.25 {
                    bits |= (UInt64(1) << bitIndex)
                }
                bitIndex &+= 1
            }
        }
        return bits
    }

    @inline(__always)
    private static func computeWHash64Pointer(
        grid32: UnsafePointer<Float>,
        ll16: UnsafeMutablePointer<Float>,
        ll8: UnsafeMutablePointer<Float>,
        work64: UnsafeMutablePointer<Float>
    ) -> UInt64 {
        // Direct fused 2x2 Haar average (32x32 -> 16x16 -> 8x8) in zero extra row passes!
        for r in 0..<16 {
            let r0 = (2 * r) * 32
            let r1 = (2 * r + 1) * 32
            let dst = r * 16
            for c in 0..<16 {
                let c2 = 2 * c
                ll16[dst &+ c] = 0.25 * (
                    grid32[r0 &+ c2] + grid32[r0 &+ c2 &+ 1] +
                    grid32[r1 &+ c2] + grid32[r1 &+ c2 &+ 1]
                )
            }
        }
        for r in 0..<8 {
            let r0 = (2 * r) * 16
            let r1 = (2 * r + 1) * 16
            let dst = r * 8
            for c in 0..<8 {
                let c2 = 2 * c
                let v = 0.25 * (
                    ll16[r0 &+ c2] + ll16[r0 &+ c2 &+ 1] +
                    ll16[r1 &+ c2] + ll16[r1 &+ c2 &+ 1]
                )
                ll8[dst &+ c] = v
                work64[dst &+ c] = v
            }
        }

        let median = median64InPlace(work64)
        var bits: UInt64 = 0
        var i = 0
        while i < 64 {
            if ll8[i] > median {
                bits |= (UInt64(1) << UInt64(i))
            }
            i &+= 1
        }
        return bits
    }

    /// 64-bit 2D Type-II DCT perceptual hash over 64 pure AC coefficients (excluding DC [0,0]).
    internal static func computePHash64(grid32: [Float]) -> UInt64 {
        grid32.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return 0 }
            if let flat = flatSolidColorHash64(grid32: ptr, count: buf.count, salt: 0x5048_4153_485F_3031) {
                return flat
            }
            return withUnsafeTemporaryAllocation(of: Float.self, capacity: 456) { slab in
                guard let b = slab.baseAddress else { return 0 }
                return computePHash64Pointer(
                    grid32: ptr,
                    temp: b,
                    dct: b.advanced(by: 256),
                    ac: b.advanced(by: 328),
                    work64: b.advanced(by: 392)
                )
            }
        }
    }

    /// 64-bit horizontal gradient hash downsampled onto 9x8 cells using precomputed fractional box integration.
    internal static func computeDHash64(grid32: [Float]) -> UInt64 {
        grid32.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return 0 }
            if let flat = flatSolidColorHash64(grid32: ptr, count: buf.count, salt: 0x4448_4153_485F_3031) {
                return flat
            }
            return withUnsafeTemporaryAllocation(of: Float.self, capacity: 72) { slab in
                guard let b = slab.baseAddress else { return 0 }
                return computeDHash64Pointer(grid32: ptr, grid9x8: b)
            }
        }
    }

    /// 64-bit 2D Haar wavelet hash (2 decomposition levels: 32x32 -> 16x16 -> 8x8 LL approximation subband).
    internal static func computeWHash64(grid32: [Float]) -> UInt64 {
        grid32.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return 0 }
            if let flat = flatSolidColorHash64(grid32: ptr, count: buf.count, salt: 0x5748_4153_485F_3031) {
                return flat
            }
            return withUnsafeTemporaryAllocation(of: Float.self, capacity: 384) { slab in
                guard let b = slab.baseAddress else { return 0 }
                return computeWHash64Pointer(
                    grid32: ptr,
                    ll16: b,
                    ll8: b.advanced(by: 256),
                    work64: b.advanced(by: 320)
                )
            }
        }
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
            // 128px matches 32x32 perceptual hashing with 16x less pixel decode bandwidth than 512px.
            generator.maximumSize = CGSize(width: 128, height: 128)
            // Proportional IDR keyframe tolerance enables fast VideoToolbox seeks without collapsing short clips.
            let tol = CMTime(seconds: min(0.5, seconds * 0.08), preferredTimescale: 600)
            generator.requestedTimeToleranceBefore = tol
            generator.requestedTimeToleranceAfter = tol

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

    /// Extracts the 3 normalized timeline keyframes (15%, 50%, 85%) for side-by-side filmstrip inspection in the Optical Loupe.
    public static func extractPreviewFrames(for asset: AVAsset, maxDimension: Int = 360) async -> [CGImage] {
        guard let durationCM = try? await asset.load(.duration) else { return [] }
        let seconds = max(0, CMTimeGetSeconds(durationCM))
        guard seconds.isFinite, seconds > 0.05 else { return [] }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxDimension, height: maxDimension)
        let tol = CMTime(seconds: min(0.5, seconds * 0.08), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tol
        generator.requestedTimeToleranceAfter = tol

        var frames: [CGImage] = []
        frames.reserveCapacity(sampleFractions.count)
        for frac in sampleFractions {
            if Task.isCancelled { return frames }
            let time = CMTime(seconds: seconds * frac, preferredTimescale: 600)
            if let (cg, _) = try? await generator.image(at: time) {
                frames.append(cg)
            }
        }
        return frames
    }
}
