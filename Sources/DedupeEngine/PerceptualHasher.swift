import Accelerate
import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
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
    private static let dctBasis: [Float] = {
        let n = gridSize
        var matrix = [Float](repeating: 0, count: n * n)
        let invN = 1.0 / Float(n)
        let scale0 = sqrt(invN)
        let scaleK = sqrt(2.0 * invN)
        for u in 0..<n {
            let alpha = (u == 0) ? scale0 : scaleK
            for x in 0..<n {
                let angle = Float.pi * (2.0 * Float(x) + 1.0) * Float(u) / (2.0 * Float(n))
                matrix[u * n + x] = alpha * cos(angle)
            }
        }
        return matrix
    }()

    private static let dctBasisTransposed: [Float] = {
        let n = gridSize
        var transposed = [Float](repeating: 0, count: n * n)
        for r in 0..<n {
            for c in 0..<n {
                transposed[c * n + r] = dctBasis[r * n + c]
            }
        }
        return transposed
    }()

    /// Bounded EXIF-normalized decode via ImageIO (max 512 px) + corrupt guard + perceptual hashes.
    public static func analyzeImageData(_ data: Data, computeVisionPrint: Bool = false) -> ImageSignature {
        guard data.count >= 16,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) >= 1
        else {
            return .corrupt
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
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

        var width = 0
        var height = 0
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            width = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
            height = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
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

    public static func analyzeCGImage(_ cgImage: CGImage, computeVisionPrint: Bool = false) -> ImageSignature {
        guard let baseGrid = rasterizeGrayscale32x32(cgImage) else {
            return .corrupt
        }

        let grids = dihedralRotations32x32(baseGrid)
        let pHashes = grids.map { computePHash64(grid32: $0) }
        let dHashes = grids.map { computeDHash64(grid32: $0) }
        let wHashes = grids.map { computeWHash64(grid32: $0) }

        var visionData: Data? = nil
        if computeVisionPrint {
            visionData = extractVisionFeaturePrint(cgImage)
        }

        return ImageSignature(
            pHashes: pHashes,
            dHashes: dHashes,
            wHashes: wHashes,
            visionPrint: visionData,
            isCorrupt: false
        )
    }

    public static func similarityPercent(
        _ lhs: ImageSignature,
        _ rhs: ImageSignature,
        algorithm: PerceptualAlgorithm,
        matchRotations: Bool
    ) -> Int {
        if !lhs.videoFrameHashes.isEmpty && !rhs.videoFrameHashes.isEmpty {
            return videoFrameSimilarity(lhs.videoFrameHashes, rhs.videoFrameHashes)
        }

        if algorithm == .visionFeaturePrint,
           let lData = lhs.visionPrint,
           let rData = rhs.visionPrint,
           let sim = visionSimilarityPercent(lData, rData)
        {
            return sim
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

        guard let l0 = lHashes.first, !rHashes.isEmpty else { return 0 }
        let candidates = matchRotations ? rHashes : [rHashes[0]]
        var bestDist = 64
        for rh in candidates {
            let d = (l0 ^ rh).nonzeroBitCount
            if d < bestDist { bestDist = d }
        }
        return Int(((64.0 - Double(bestDist)) / 64.0 * 100.0).rounded())
    }

    // MARK: - Internal DSP / Wavelet / Vision kernels

    private static func rasterizeGrayscale32x32(_ cgImage: CGImage) -> [Float]? {
        let n = gridSize
        var pixels = [UInt8](repeating: 0, count: n * n)
        let graySpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: n,
            height: n,
            bitsPerComponent: 8,
            bytesPerRow: n,
            space: graySpace,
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

    /// 64-bit 2D Type-II DCT perceptual hash via Accelerate vDSP matrix multiplication: C = B * G * B^T.
    internal static func computePHash64(grid32: [Float]) -> UInt64 {
        let n = gridSize
        var temp = [Float](repeating: 0, count: n * n)
        var dct = [Float](repeating: 0, count: n * n)

        vDSP_mmul(dctBasis, 1, grid32, 1, &temp, 1, vDSP_Length(n), vDSP_Length(n), vDSP_Length(n))
        vDSP_mmul(temp, 1, dctBasisTransposed, 1, &dct, 1, vDSP_Length(n), vDSP_Length(n), vDSP_Length(n))

        var ac = [Float]()
        ac.reserveCapacity(64)
        for u in 0..<8 {
            for v in 0..<8 {
                ac.append(dct[u * n + v])
            }
        }

        // Exclude DC [0,0] when computing median so uniform brightness shifts do not flip bits.
        var sortedAC = Array(ac.dropFirst())
        sortedAC.sort()
        let median = sortedAC[sortedAC.count / 2]

        var bits: UInt64 = 0
        for i in 0..<64 {
            if i == 0 {
                if ac[0] > median { bits |= 1 }
            } else if ac[i] > median {
                bits |= (UInt64(1) << UInt64(i))
            }
        }
        return bits
    }

    /// 64-bit horizontal gradient hash downsampled onto 9x8 cells from the normalized 32x32 grid.
    internal static func computeDHash64(grid32: [Float]) -> UInt64 {
        let n = gridSize
        var grid9x8 = [Float](repeating: 0, count: 9 * 8)
        for ry in 0..<8 {
            let y0 = (ry * n) / 8
            let y1 = max(y0 + 1, ((ry + 1) * n) / 8)
            for rx in 0..<9 {
                let x0 = (rx * n) / 9
                let x1 = max(x0 + 1, ((rx + 1) * n) / 9)
                var sum: Float = 0
                var count: Float = 0
                for y in y0..<y1 {
                    for x in x0..<x1 {
                        sum += grid32[y * n + x]
                        count += 1
                    }
                }
                grid9x8[ry * 9 + rx] = sum / max(1, count)
            }
        }

        var bits: UInt64 = 0
        var bitIndex: UInt64 = 0
        for ry in 0..<8 {
            for rx in 0..<8 {
                if grid9x8[ry * 9 + rx] > grid9x8[ry * 9 + rx + 1] {
                    bits |= (UInt64(1) << bitIndex)
                }
                bitIndex += 1
            }
        }
        return bits
    }

    /// 64-bit 2D Haar wavelet hash (2 decomposition levels: 32x32 -> 16x16 -> 8x8 LL approximation subband).
    internal static func computeWHash64(grid32: [Float]) -> UInt64 {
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

    private static func extractVisionFeaturePrint(_ cgImage: CGImage) -> Data? {
        let request = VNGenerateImageFeaturePrintRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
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
            // L2-normalize once so similarity is a single fast vDSP dot product in [0, 1].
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

    private static func videoFrameSimilarity(_ lhs: [UInt64], _ rhs: [UInt64]) -> Int {
        let count = min(lhs.count, rhs.count)
        guard count > 0 else { return 0 }
        var totalBits = 0
        for i in 0..<count {
            totalBits += (lhs[i] ^ rhs[i]).nonzeroBitCount
        }
        let maxBits = count * 64
        return Int(((Double(maxBits - totalBits) / Double(maxBits)) * 100.0).rounded())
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
            var primarySig: ImageSignature?

            for frac in sampleFractions {
                let time = CMTime(seconds: seconds * frac, preferredTimescale: 600)
                if let (cgImage, _) = try? await generator.image(at: time) {
                    let sig = PerceptualHasher.analyzeCGImage(cgImage, computeVisionPrint: false)
                    if !sig.isCorrupt, let h = sig.pHashes.first {
                        frameHashes.append(h)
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
                visionPrint: nil,
                videoFrameHashes: frameHashes,
                isCorrupt: false
            )
            return (combined, seconds, width, height)
        } catch {
            return (.corrupt, 0, 0, 0)
        }
    }
}
