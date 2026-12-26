import Foundation
import Photos

public enum PhotoStagerError: LocalizedError {
    case unauthorized
    case albumCreationFailed

    public var errorDescription: String? {
        switch self {
        case .unauthorized:
            return "Apple Photos access was denied. Enable Photos access in System Settings -> Privacy & Security -> Photos."
        case .albumCreationFailed:
            return "Could not find or create the Review Duplicates album."
        }
    }
}

public struct UserAlbumInfo: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let estimatedCount: Int

    public init(id: String, title: String, estimatedCount: Int) {
        self.id = id
        self.title = title
        self.estimatedCount = estimatedCount
    }
}

public actor PhotoAlbumStager {
    public static let defaultAlbumTitle = "Review Duplicates"
    private static let batchSize = 500

    public init() {}

    public func authorizationStatus() -> PHAuthorizationStatus {
        PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    public func requestAccess() async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        return status == .authorized || status == .limited
    }

    public func fetchUserAlbums() async -> [UserAlbumInfo] {
        guard await requestAccess() else { return [] }
        let collections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
        var result: [UserAlbumInfo] = []
        collections.enumerateObjects { collection, _, _ in
            guard let title = collection.localizedTitle,
                  title != Self.defaultAlbumTitle
            else { return }
            let rawEst = collection.estimatedAssetCount
            let safeEst = (rawEst == NSNotFound) ? 0 : max(0, rawEst)
            result.append(UserAlbumInfo(
                id: collection.localIdentifier,
                title: title,
                estimatedCount: safeEst
            ))
        }
        return result.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    public func assetIDs(inAlbumsWithIDs albumIDs: Set<String>) -> Set<String> {
        guard !albumIDs.isEmpty else { return [] }
        let collections = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: Array(albumIDs), options: nil)
        var locked = Set<String>()
        collections.enumerateObjects { album, _, _ in
            let assets = PHAsset.fetchAssets(in: album, options: nil)
            assets.enumerateObjects { asset, _, _ in
                locked.insert(asset.localIdentifier)
            }
        }
        return locked
    }

    /// Adds the given PHAsset localIdentifiers into the "Review Duplicates" album in 500-item batches without duplicating existing entries.
    public func stageCandidates(
        assetIdentifiers: [String],
        albumTitle: String = PhotoAlbumStager.defaultAlbumTitle
    ) async throws -> Int {
        guard !assetIdentifiers.isEmpty else { return 0 }
        guard await requestAccess() else { throw PhotoStagerError.unauthorized }

        let album = try await findOrCreateAlbum(titled: albumTitle)

        let existingFetch = PHAsset.fetchAssets(in: album, options: nil)
        var existingIDs = Set<String>()
        existingIDs.reserveCapacity(max(0, existingFetch.count))
        autoreleasepool {
            existingFetch.enumerateObjects { asset, _, _ in
                existingIDs.insert(asset.localIdentifier)
            }
        }

        let uniqueNewIDs = Array(Set(assetIdentifiers).subtracting(existingIDs))
        guard !uniqueNewIDs.isEmpty else { return 0 }

        var totalAdded = 0
        var start = 0
        while start < uniqueNewIDs.count {
            let end = min(start + Self.batchSize, uniqueNewIDs.count)
            let chunk = Array(uniqueNewIDs[start..<end])
            let assetsToAdd = autoreleasepool {
                PHAsset.fetchAssets(withLocalIdentifiers: chunk, options: nil)
            }
            if assetsToAdd.count > 0 {
                try await PHPhotoLibrary.shared().performChanges {
                    if let req = PHAssetCollectionChangeRequest(for: album) {
                        req.addAssets(assetsToAdd)
                    }
                }
                totalAdded += assetsToAdd.count
            }
            start = end
        }
        return totalAdded
    }

    /// Removes the given PHAsset localIdentifiers from the "Review Duplicates" album without touching the library originals.
    public func unstageCandidates(
        assetIdentifiers: [String],
        albumTitle: String = PhotoAlbumStager.defaultAlbumTitle
    ) async throws -> Int {
        guard !assetIdentifiers.isEmpty else { return 0 }
        guard await requestAccess() else { throw PhotoStagerError.unauthorized }

        let fetchOptions = PHFetchOptions()
        fetchOptions.predicate = NSPredicate(format: "title = %@", albumTitle)
        let collections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: fetchOptions)
        guard let album = collections.firstObject else { return 0 }

        let uniqueIDs = Array(Set(assetIdentifiers))
        var totalRemoved = 0
        var start = 0
        while start < uniqueIDs.count {
            let end = min(start + Self.batchSize, uniqueIDs.count)
            let chunk = Array(uniqueIDs[start..<end])
            let assetsToRemove = autoreleasepool {
                PHAsset.fetchAssets(withLocalIdentifiers: chunk, options: nil)
            }
            if assetsToRemove.count > 0 {
                try await PHPhotoLibrary.shared().performChanges {
                    if let req = PHAssetCollectionChangeRequest(for: album) {
                        req.removeAssets(assetsToRemove)
                    }
                }
                totalRemoved += assetsToRemove.count
            }
            start = end
        }
        return totalRemoved
    }

    private func findOrCreateAlbum(titled title: String) async throws -> PHAssetCollection {
        let fetchOptions = PHFetchOptions()
        fetchOptions.predicate = NSPredicate(format: "title = %@", title)
        let collections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: fetchOptions)
        if let existing = collections.firstObject {
            return existing
        }

        let createdID = try await createAlbumReturningIdentifier(titled: title)
        guard let created = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [createdID], options: nil).firstObject else {
            throw PhotoStagerError.albumCreationFailed
        }
        return created
    }

    private func createAlbumReturningIdentifier(titled title: String) async throws -> String {
        final class Box: @unchecked Sendable { var id: String? }
        let box = Box()
        try await PHPhotoLibrary.shared().performChanges {
            let createReq = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
            box.id = createReq.placeholderForCreatedAssetCollection.localIdentifier
        }
        guard let id = box.id else {
            throw PhotoStagerError.albumCreationFailed
        }
        return id
    }
}
