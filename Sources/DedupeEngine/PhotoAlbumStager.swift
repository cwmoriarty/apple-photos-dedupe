import Foundation
import Photos

public enum PhotoStagerError: LocalizedError {
    case unauthorized
    case albumCreationFailed

    public var errorDescription: String? {
        switch self {
        case .unauthorized:
            return "Apple Photos access was denied. Enable Photos access in System Settings -> Privacy & Security."
        case .albumCreationFailed:
            return "Could not find or create the Review Duplicates album."
        }
    }
}

public actor PhotoAlbumStager {
    public static let defaultAlbumTitle = "Review Duplicates"

    public init() {}

    public func requestAccess() async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        return status == .authorized || status == .limited
    }

    /// Adds the given PHAsset localIdentifiers into the "Review Duplicates" album without duplicating existing entries.
    public func stageCandidates(
        assetIdentifiers: [String],
        albumTitle: String = PhotoAlbumStager.defaultAlbumTitle
    ) async throws -> Int {
        guard !assetIdentifiers.isEmpty else { return 0 }
        guard await requestAccess() else { throw PhotoStagerError.unauthorized }

        let album = try await findOrCreateAlbum(titled: albumTitle)

        let existingFetch = PHAsset.fetchAssets(in: album, options: nil)
        var existingIDs = Set<String>()
        existingFetch.enumerateObjects { asset, _, _ in
            existingIDs.insert(asset.localIdentifier)
        }

        let newIDs = assetIdentifiers.filter { !existingIDs.contains($0) }
        guard !newIDs.isEmpty else { return 0 }

        let assetsToAdd = PHAsset.fetchAssets(withLocalIdentifiers: newIDs, options: nil)
        try await PHPhotoLibrary.shared().performChanges {
            if let req = PHAssetCollectionChangeRequest(for: album) {
                req.addAssets(assetsToAdd)
            }
        }
        return assetsToAdd.count
    }

    private func findOrCreateAlbum(titled title: String) async throws -> PHAssetCollection {
        let fetchOptions = PHFetchOptions()
        fetchOptions.predicate = NSPredicate(format: "title = %@", title)
        let collections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: fetchOptions)
        if let existing = collections.firstObject {
            return existing
        }

        nonisolated(unsafe) var placeholderID: String?
        try await PHPhotoLibrary.shared().performChanges {
            let createReq = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
            placeholderID = createReq.placeholderForCreatedAssetCollection.localIdentifier
        }

        guard let id = placeholderID,
              let created = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
        else {
            throw PhotoStagerError.albumCreationFailed
        }
        return created
    }
}
