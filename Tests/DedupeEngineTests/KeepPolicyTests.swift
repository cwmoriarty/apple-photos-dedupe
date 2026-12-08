import Foundation
import Testing
@testable import DedupeEngine

@Suite("KeepPolicy")
struct KeepPolicyTests {
    @Test("Keeps highest resolution non-corrupt asset and protects favorites")
    func keepsBestAndProtectsFavorites() {
        let olderHiRes = CandidateAsset(
            id: "A",
            filename: "IMG_0001.HEIC",
            pixelWidth: 4032,
            pixelHeight: 3024,
            byteSize: 3_200_000,
            creationDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let exportedCopy = CandidateAsset(
            id: "B",
            filename: "IMG_0001_small.jpg",
            pixelWidth: 1920,
            pixelHeight: 1440,
            byteSize: 600_000,
            creationDate: Date(timeIntervalSince1970: 1_700_000_500)
        )
        let favoriteCopy = CandidateAsset(
            id: "C",
            filename: "IMG_0001_fav.jpg",
            pixelWidth: 1920,
            pixelHeight: 1440,
            byteSize: 650_000,
            creationDate: Date(timeIntervalSince1970: 1_700_000_900),
            isFavorite: true
        )

        let policy = KeepPolicy(protectFavorites: true, timePreference: .oldest)
        let result = policy.selectDuplicatesToStage(in: [olderHiRes, exportedCopy, favoriteCopy])

        #expect(result.keeperID == "C")
        #expect(result.stageIDs == ["A", "B"])
    }

    @Test("Never elects a corrupt asset as keeper")
    func skipsCorruptKeeper() {
        let corruptLarge = CandidateAsset(
            id: "bad",
            filename: "broken.jpg",
            pixelWidth: 8000,
            pixelHeight: 6000,
            byteSize: 12_000_000,
            creationDate: nil,
            isCorrupt: true
        )
        let intact = CandidateAsset(
            id: "good",
            filename: "intact.jpg",
            pixelWidth: 4032,
            pixelHeight: 3024,
            byteSize: 3_000_000,
            creationDate: nil,
            isCorrupt: false
        )

        let result = KeepPolicy().selectDuplicatesToStage(in: [corruptLarge, intact])
        #expect(result.keeperID == "good")
        #expect(result.stageIDs == ["bad"])
    }

    @Test("Format fidelity (RAW > PNG > HEIC > JPEG) ranks above slight pixel dimension differences")
    func formatFidelityBeatsSlightPixelDifference() {
        let slightlyLargerJPEG = CandidateAsset(
            id: "jpeg",
            filename: "IMG_2001.JPG",
            pixelWidth: 4048,
            pixelHeight: 3036,
            byteSize: 6_000_000,
            creationDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let cameraRAW = CandidateAsset(
            id: "raw",
            filename: "IMG_2001.DNG",
            pixelWidth: 4032,
            pixelHeight: 3024,
            byteSize: 24_000_000,
            creationDate: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let decision = KeepPolicy().selectDuplicatesToStage(in: [slightlyLargerJPEG, cameraRAW])
        #expect(decision.keeperID == "raw")
        #expect(decision.stageIDs == ["jpeg"])
    }

    @Test("Format labels accurately distinguish video and image containers and excluded assets skip staging")
    func formatLabelsAndPerAssetExclusions() {
        let mp4 = CandidateAsset(id: "v1", filename: "Clip.mp4", pixelWidth: 1920, pixelHeight: 1080, byteSize: 10_000_000, creationDate: nil, mediaKind: .video)
        let mov = CandidateAsset(id: "v2", filename: "Clip.MOV", pixelWidth: 1920, pixelHeight: 1080, byteSize: 12_000_000, creationDate: nil, mediaKind: .video)
        let webp = CandidateAsset(id: "w1", filename: "Shot.webp", pixelWidth: 1600, pixelHeight: 1200, byteSize: 400_000, creationDate: nil)
        let png = CandidateAsset(id: "p1", filename: "Shot.png", pixelWidth: 1600, pixelHeight: 1200, byteSize: 2_400_000, creationDate: nil)
        let raw = CandidateAsset(id: "r1", filename: "Shot.DNG", pixelWidth: 4032, pixelHeight: 3024, byteSize: 22_000_000, creationDate: nil)
        let jpg = CandidateAsset(id: "j1", filename: "Shot.jpg", pixelWidth: 1600, pixelHeight: 1200, byteSize: 500_000, creationDate: nil)

        #expect(mp4.formatLabel == "MP4")
        #expect(mov.formatLabel == "MOV")
        #expect(webp.formatLabel == "WebP")
        #expect(png.formatLabel == "PNG")
        #expect(raw.formatLabel == "RAW")
        #expect(jpg.formatLabel == "JPEG")

        let group = DuplicateGroup(
            matchTier: .perceptualImage,
            similarityPercent: 95,
            assets: [png, webp, jpg],
            keeperID: png.id,
            stageIDs: [webp.id, jpg.id]
        )
        let stageable = group.stageableAssets(overrideKeeperID: nil, excludedAssetIDs: [webp.id], protectFavorites: true)
        #expect(stageable.map(\.id) == [jpg.id])
        #expect(group.reclaimableBytes(overrideKeeperID: nil, excludedAssetIDs: [webp.id], protectFavorites: true) == 500_000)
    }
}
