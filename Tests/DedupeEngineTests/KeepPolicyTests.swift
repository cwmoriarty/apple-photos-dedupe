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

    @Test("KeepPolicy maintains strict total order when some copies lack EXIF creationDate and prefers dated copies")
    func strictTotalOrderWithMissingCreationDate() {
        let newerDated = CandidateAsset(
            id: "1",
            filename: "IMG_A.JPG",
            pixelWidth: 4032,
            pixelHeight: 3024,
            byteSize: 2_000_000,
            creationDate: Date(timeIntervalSince1970: 1_700_000_500)
        )
        let missingDate = CandidateAsset(
            id: "2",
            filename: "IMG_B.JPG",
            pixelWidth: 4032,
            pixelHeight: 3024,
            byteSize: 2_000_000,
            creationDate: nil
        )
        let olderDated = CandidateAsset(
            id: "3",
            filename: "IMG_C.JPG",
            pixelWidth: 4032,
            pixelHeight: 3024,
            byteSize: 2_000_000,
            creationDate: Date(timeIntervalSince1970: 1_700_000_100)
        )

        let oldestPolicy = KeepPolicy(protectFavorites: true, timePreference: .oldest)
        let perms: [[CandidateAsset]] = [
            [newerDated, missingDate, olderDated],
            [newerDated, olderDated, missingDate],
            [missingDate, newerDated, olderDated],
            [missingDate, olderDated, newerDated],
            [olderDated, newerDated, missingDate],
            [olderDated, missingDate, newerDated],
        ]
        for perm in perms {
            let decision = oldestPolicy.selectDuplicatesToStage(in: perm)
            #expect(decision.keeperID == "3")
            #expect(decision.stageIDs == ["1", "2"])
        }

        // Even with a single dated copy vs a lower-ID undated copy, the dated copy must win
        let singleDatedVsNil = oldestPolicy.selectDuplicatesToStage(in: [missingDate, olderDated])
        #expect(singleDatedVsNil.keeperID == "3")

        let newestPolicy = KeepPolicy(protectFavorites: true, timePreference: .newest)
        for perm in perms {
            let decision = newestPolicy.selectDuplicatesToStage(in: perm)
            #expect(decision.keeperID == "1")
            #expect(decision.stageIDs == ["3", "2"])
        }
    }

    @Test("Tiny lossless PNG thumbnail never displaces a full-resolution camera HEIC or JPEG original")
    func tinyPNGThumbnailNeverBeatsFullResCameraOriginal() {
        let fullResHEIC = CandidateAsset(
            id: "full-heic",
            filename: "IMG_4812.HEIC",
            pixelWidth: 8064,
            pixelHeight: 6048,
            byteSize: 8_200_000,
            creationDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let tinyPNGThumb = CandidateAsset(
            id: "tiny-png",
            filename: "thumb.png",
            pixelWidth: 320,
            pixelHeight: 240,
            byteSize: 95_000,
            creationDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let webJPG = CandidateAsset(
            id: "web-jpg",
            filename: "share.jpg",
            pixelWidth: 1600,
            pixelHeight: 1200,
            byteSize: 420_000,
            creationDate: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let policy = KeepPolicy()
        for perm in [
            [tinyPNGThumb, fullResHEIC, webJPG],
            [fullResHEIC, webJPG, tinyPNGThumb],
            [webJPG, tinyPNGThumb, fullResHEIC],
        ] {
            let decision = policy.selectDuplicatesToStage(in: perm)
            #expect(decision.keeperID == "full-heic")
            #expect(Set(decision.stageIDs) == Set(["tiny-png", "web-jpg"]))
        }
        let reason = policy.decisionReason(keeper: fullResHEIC, over: tinyPNGThumb)
        #expect(reason.contains("Substantially higher resolution"))
    }
}
