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
}
