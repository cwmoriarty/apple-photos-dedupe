import Foundation
import SQLite3

public enum HashCacheError: LocalizedError {
    case openFailed(String)
    case sqlFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let msg): return "Failed to open hash cache database: \(msg)"
        case .sqlFailed(let msg): return "Hash cache SQL error: \(msg)"
        }
    }
}

public struct CachedAssetRecord: Sendable {
    public let assetID: String
    public let modificationTimestamp: Double
    public let byteSize: Int64
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let duration: Double
    public let filename: String?
    public let uti: String?
    public let partialSHA256: String?
    public let fullSHA256: String?
    public let signature: ImageSignature?
}

public struct CacheUpsertEntry: Sendable {
    public let assetID: String
    public let modificationTimestamp: Double
    public let byteSize: Int64
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let duration: Double
    public let filename: String?
    public let uti: String?
    public let partialSHA256: String?
    public let fullSHA256: String?
    public let signature: ImageSignature?

    public init(
        assetID: String,
        modificationTimestamp: Double,
        byteSize: Int64,
        pixelWidth: Int = 0,
        pixelHeight: Int = 0,
        duration: Double = 0,
        filename: String? = nil,
        uti: String? = nil,
        partialSHA256: String? = nil,
        fullSHA256: String? = nil,
        signature: ImageSignature? = nil
    ) {
        self.assetID = assetID
        self.modificationTimestamp = modificationTimestamp
        self.byteSize = byteSize
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.duration = duration
        self.filename = filename
        self.uti = uti
        self.partialSHA256 = partialSHA256
        self.fullSHA256 = fullSHA256
        self.signature = signature
    }
}

/// Persistent SQLite3 WAL cache keyed by (asset_id, mod_timestamp, byte_size).
/// Reuses prepared statements, supports batched transactions, and refuses to persist corrupt or iCloud-skipped signatures.
public actor HashCacheStore {
    nonisolated(unsafe) private var db: OpaquePointer?
    nonisolated(unsafe) private var lookupStmt: OpaquePointer?
    nonisolated(unsafe) private var upsertStmt: OpaquePointer?
    private let databaseFileURL: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public static func defaultDatabaseURL() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let dir = base.appendingPathComponent("apple-photos-dedupe", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbFile = dir.appendingPathComponent("hash_cache_v1.sqlite")
        if !FileManager.default.fileExists(atPath: dbFile.path) {
            for legacyFolder in ["PhotosDedupe", "ApplePhotosDedupe"] {
                let legacyDir = base.appendingPathComponent(legacyFolder, isDirectory: true)
                let legacyDB = legacyDir.appendingPathComponent("hash_cache_v1.sqlite")
                if FileManager.default.fileExists(atPath: legacyDB.path) {
                    // Move main DB together with any WAL/SHM sidecars so uncheckpointed rows (e.g. 400k scans) are preserved intact.
                    for suffix in ["", "-wal", "-shm"] {
                        let src = legacyDir.appendingPathComponent("hash_cache_v1.sqlite\(suffix)")
                        let dst = dir.appendingPathComponent("hash_cache_v1.sqlite\(suffix)")
                        if FileManager.default.fileExists(atPath: src.path),
                           !FileManager.default.fileExists(atPath: dst.path)
                        {
                            try? FileManager.default.moveItem(at: src, to: dst)
                        }
                    }
                    break
                }
            }
        }
        return dbFile
    }

    public init(databaseURL: URL? = nil) throws {
        let targetURL = try databaseURL ?? Self.defaultDatabaseURL()
        self.databaseFileURL = targetURL
        try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(targetURL.path, &handle, flags, nil) != SQLITE_OK {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            if let handle { sqlite3_close(handle) }
            throw HashCacheError.openFailed(msg)
        }
        self.db = handle
        sqlite3_busy_timeout(handle, 5_000)

        let bootstrapSQL = """
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        PRAGMA wal_autocheckpoint = 1000;
        PRAGMA temp_store = MEMORY;
        PRAGMA mmap_size = 268435456;
        CREATE TABLE IF NOT EXISTS asset_hashes (
            asset_id TEXT PRIMARY KEY NOT NULL,
            mod_timestamp REAL NOT NULL,
            byte_size INTEGER NOT NULL,
            pixel_width INTEGER NOT NULL DEFAULT 0,
            pixel_height INTEGER NOT NULL DEFAULT 0,
            duration REAL NOT NULL DEFAULT 0,
            filename TEXT,
            uti TEXT,
            partial_sha256 TEXT,
            full_sha256 TEXT,
            signature_json BLOB
        );
        """
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(handle, bootstrapSQL, nil, nil, &errMsg) != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? "schema init failed"
            sqlite3_free(errMsg)
            throw HashCacheError.sqlFailed(message)
        }

        // Migrate v1.0.0 databases seamlessly if columns were added in v1.0.1.
        let migrations = [
            "ALTER TABLE asset_hashes ADD COLUMN pixel_width INTEGER NOT NULL DEFAULT 0;",
            "ALTER TABLE asset_hashes ADD COLUMN pixel_height INTEGER NOT NULL DEFAULT 0;",
            "ALTER TABLE asset_hashes ADD COLUMN duration REAL NOT NULL DEFAULT 0;",
            "ALTER TABLE asset_hashes ADD COLUMN filename TEXT;",
            "ALTER TABLE asset_hashes ADD COLUMN uti TEXT;",
        ]
        for sql in migrations {
            sqlite3_exec(handle, sql, nil, nil, nil)
        }

        let lookupSQL = """
        SELECT mod_timestamp, byte_size, pixel_width, pixel_height, duration, filename, uti, partial_sha256, full_sha256, signature_json
        FROM asset_hashes
        WHERE asset_id = ?1;
        """
        var lStmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, lookupSQL, -1, &lStmt, nil) == SQLITE_OK else {
            throw HashCacheError.sqlFailed(String(cString: sqlite3_errmsg(handle)))
        }
        self.lookupStmt = lStmt

        let upsertSQL = """
        INSERT INTO asset_hashes (
            asset_id, mod_timestamp, byte_size, pixel_width, pixel_height, duration, filename, uti, partial_sha256, full_sha256, signature_json
        )
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)
        ON CONFLICT(asset_id) DO UPDATE SET
            pixel_width = CASE
                WHEN ABS(excluded.mod_timestamp - asset_hashes.mod_timestamp) >= 0.001
                  OR (excluded.byte_size > 0 AND asset_hashes.byte_size > 0 AND excluded.byte_size != asset_hashes.byte_size)
                THEN excluded.pixel_width
                WHEN excluded.pixel_width > 0 THEN excluded.pixel_width
                ELSE asset_hashes.pixel_width
            END,
            pixel_height = CASE
                WHEN ABS(excluded.mod_timestamp - asset_hashes.mod_timestamp) >= 0.001
                  OR (excluded.byte_size > 0 AND asset_hashes.byte_size > 0 AND excluded.byte_size != asset_hashes.byte_size)
                THEN excluded.pixel_height
                WHEN excluded.pixel_height > 0 THEN excluded.pixel_height
                ELSE asset_hashes.pixel_height
            END,
            duration = CASE
                WHEN ABS(excluded.mod_timestamp - asset_hashes.mod_timestamp) >= 0.001
                  OR (excluded.byte_size > 0 AND asset_hashes.byte_size > 0 AND excluded.byte_size != asset_hashes.byte_size)
                THEN excluded.duration
                WHEN excluded.duration > 0 THEN excluded.duration
                ELSE asset_hashes.duration
            END,
            filename = CASE
                WHEN ABS(excluded.mod_timestamp - asset_hashes.mod_timestamp) >= 0.001
                  OR (excluded.byte_size > 0 AND asset_hashes.byte_size > 0 AND excluded.byte_size != asset_hashes.byte_size)
                THEN excluded.filename
                ELSE COALESCE(excluded.filename, asset_hashes.filename)
            END,
            uti = CASE
                WHEN ABS(excluded.mod_timestamp - asset_hashes.mod_timestamp) >= 0.001
                  OR (excluded.byte_size > 0 AND asset_hashes.byte_size > 0 AND excluded.byte_size != asset_hashes.byte_size)
                THEN excluded.uti
                ELSE COALESCE(excluded.uti, asset_hashes.uti)
            END,
            partial_sha256 = CASE
                WHEN ABS(excluded.mod_timestamp - asset_hashes.mod_timestamp) >= 0.001
                  OR (excluded.byte_size > 0 AND asset_hashes.byte_size > 0 AND excluded.byte_size != asset_hashes.byte_size)
                THEN excluded.partial_sha256
                ELSE COALESCE(excluded.partial_sha256, asset_hashes.partial_sha256)
            END,
            full_sha256 = CASE
                WHEN ABS(excluded.mod_timestamp - asset_hashes.mod_timestamp) >= 0.001
                  OR (excluded.byte_size > 0 AND asset_hashes.byte_size > 0 AND excluded.byte_size != asset_hashes.byte_size)
                THEN excluded.full_sha256
                ELSE COALESCE(excluded.full_sha256, asset_hashes.full_sha256)
            END,
            signature_json = CASE
                WHEN ABS(excluded.mod_timestamp - asset_hashes.mod_timestamp) >= 0.001
                  OR (excluded.byte_size > 0 AND asset_hashes.byte_size > 0 AND excluded.byte_size != asset_hashes.byte_size)
                THEN excluded.signature_json
                ELSE COALESCE(excluded.signature_json, asset_hashes.signature_json)
            END,
            byte_size = CASE
                WHEN ABS(excluded.mod_timestamp - asset_hashes.mod_timestamp) >= 0.001 THEN excluded.byte_size
                WHEN excluded.byte_size > 0 THEN excluded.byte_size
                ELSE asset_hashes.byte_size
            END,
            mod_timestamp = excluded.mod_timestamp;
        """
        var uStmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, upsertSQL, -1, &uStmt, nil) == SQLITE_OK else {
            throw HashCacheError.sqlFailed(String(cString: sqlite3_errmsg(handle)))
        }
        self.upsertStmt = uStmt

        if databaseURL == nil {
            let supportBase = targetURL.deletingLastPathComponent().deletingLastPathComponent()
            for legacyFolder in ["PhotosDedupe", "ApplePhotosDedupe"] {
                let legacyDB = supportBase
                    .appendingPathComponent(legacyFolder, isDirectory: true)
                    .appendingPathComponent("hash_cache_v1.sqlite")
                if FileManager.default.fileExists(atPath: legacyDB.path) {
                    _ = try? Self.importLegacyDatabase(into: handle, from: legacyDB)
                }
            }
        }
    }

    /// Safely attaches and merges rows from a legacy WAL/v1.0.0/v1.0.1 SQLite cache into this database,
    /// preserving any existing rows via `INSERT OR IGNORE` and archiving the imported legacy file once complete.
    public func importLegacyCacheIfPresent(from legacyDBURL: URL) throws -> Int {
        try Self.importLegacyDatabase(into: db, from: legacyDBURL)
    }

    private static func importLegacyDatabase(into db: OpaquePointer?, from legacyDBURL: URL) throws -> Int {
        guard let db, FileManager.default.fileExists(atPath: legacyDBURL.path) else {
            return 0
        }

        var attachStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "ATTACH DATABASE ?1 AS legacy;", -1, &attachStmt, nil) == SQLITE_OK else {
            throw HashCacheError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = legacyDBURL.path.withCString { cStr in
            sqlite3_bind_text(attachStmt, 1, cStr, -1, transient)
        }
        let attached = (sqlite3_step(attachStmt) == SQLITE_DONE)
        sqlite3_finalize(attachStmt)
        guard attached else {
            throw HashCacheError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }

        var importedCount = 0
        do {
            var cols = Set<String>()
            var infoStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "PRAGMA legacy.table_info(asset_hashes);", -1, &infoStmt, nil) == SQLITE_OK {
                while sqlite3_step(infoStmt) == SQLITE_ROW {
                    if sqlite3_column_type(infoStmt, 1) != SQLITE_NULL,
                       let ptr = sqlite3_column_text(infoStmt, 1)
                    {
                        cols.insert(String(cString: ptr))
                    }
                }
                sqlite3_finalize(infoStmt)
            }

            if cols.contains("asset_id") {
                let pwExpr = cols.contains("pixel_width") ? "pixel_width" : "0"
                let phExpr = cols.contains("pixel_height") ? "pixel_height" : "0"
                let durExpr = cols.contains("duration") ? "duration" : "0"
                let fnExpr = cols.contains("filename") ? "filename" : "NULL"
                let utiExpr = cols.contains("uti") ? "uti" : "NULL"
                let mergeSQL = """
                INSERT OR IGNORE INTO main.asset_hashes (
                    asset_id, mod_timestamp, byte_size, pixel_width, pixel_height, duration, filename, uti, partial_sha256, full_sha256, signature_json
                )
                SELECT
                    asset_id, mod_timestamp, byte_size, \(pwExpr), \(phExpr), \(durExpr), \(fnExpr), \(utiExpr), partial_sha256, full_sha256, signature_json
                FROM legacy.asset_hashes;
                """
                let before = sqlite3_total_changes(db)
                if sqlite3_exec(db, mergeSQL, nil, nil, nil) != SQLITE_OK {
                    throw HashCacheError.sqlFailed(String(cString: sqlite3_errmsg(db)))
                }
                importedCount = max(0, Int(sqlite3_total_changes(db) - before))
            }
        } catch {
            sqlite3_exec(db, "DETACH DATABASE legacy;", nil, nil, nil)
            throw error
        }

        sqlite3_exec(db, "DETACH DATABASE legacy;", nil, nil, nil)

        let archivedURL = legacyDBURL.appendingPathExtension("migrated")
        try? FileManager.default.removeItem(at: archivedURL)
        try? FileManager.default.moveItem(at: legacyDBURL, to: archivedURL)
        for sidecar in ["-wal", "-shm"] {
            let sidecarURL = URL(fileURLWithPath: legacyDBURL.path + sidecar)
            try? FileManager.default.removeItem(at: sidecarURL)
        }
        return importedCount
    }

    deinit {
        if let lookupStmt { sqlite3_finalize(lookupStmt) }
        if let upsertStmt { sqlite3_finalize(upsertStmt) }
        if let db { sqlite3_close(db) }
    }

    /// Look up by assetID and modificationTimestamp. When expectedByteSize > 0, byte_size must also match.
    public func lookup(assetID: String, modificationTimestamp: Double, byteSize: Int64 = 0) throws -> CachedAssetRecord? {
        guard let stmt = lookupStmt else { return nil }
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        defer { sqlite3_reset(stmt) }

        bindText(stmt, index: 1, value: assetID)

        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return nil
        }

        let cachedMod = sqlite3_column_double(stmt, 0)
        let cachedSize = sqlite3_column_int64(stmt, 1)
        guard abs(cachedMod - modificationTimestamp) < 0.001 else {
            return nil
        }
        if byteSize > 0 && cachedSize > 0 && cachedSize != byteSize {
            return nil
        }

        let width = Int(sqlite3_column_int64(stmt, 2))
        let height = Int(sqlite3_column_int64(stmt, 3))
        let duration = sqlite3_column_double(stmt, 4)
        let filename = columnText(stmt, index: 5)
        let uti = columnText(stmt, index: 6)
        let partial = columnText(stmt, index: 7)
        let full = columnText(stmt, index: 8)
        var sig: ImageSignature?
        if let decoded = decodeSignatureColumn(stmt, index: 9),
           !decoded.isCorrupt,
           !decoded.isSkippedICloud
        {
            sig = decoded
        }

        return CachedAssetRecord(
            assetID: assetID,
            modificationTimestamp: cachedMod,
            byteSize: cachedSize,
            pixelWidth: width,
            pixelHeight: height,
            duration: duration,
            filename: filename,
            uti: uti,
            partialSHA256: partial,
            fullSHA256: full,
            signature: sig
        )
    }

    /// Bulk-loads all valid cached records in a single SQLite scan (zero intermediate Data copies on APD1 blobs).
    public func loadAll() throws -> [String: CachedAssetRecord] {
        guard let db else { return [:] }
        var rowCount = 16_384
        var countStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM asset_hashes;", -1, &countStmt, nil) == SQLITE_OK {
            if sqlite3_step(countStmt) == SQLITE_ROW {
                rowCount = max(16_384, Int(sqlite3_column_int64(countStmt, 0)))
            }
            sqlite3_finalize(countStmt)
        }

        let sql = """
        SELECT asset_id, mod_timestamp, byte_size, pixel_width, pixel_height, duration, filename, uti, partial_sha256, full_sha256, signature_json
        FROM asset_hashes;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw HashCacheError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        var results: [String: CachedAssetRecord] = [:]
        results.reserveCapacity(rowCount)

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let assetID = columnText(stmt, index: 0) else { continue }
            let cachedMod = sqlite3_column_double(stmt, 1)
            let cachedSize = sqlite3_column_int64(stmt, 2)
            let width = Int(sqlite3_column_int64(stmt, 3))
            let height = Int(sqlite3_column_int64(stmt, 4))
            let duration = sqlite3_column_double(stmt, 5)
            let filename = columnText(stmt, index: 6)
            let uti = columnText(stmt, index: 7)
            let partial = columnText(stmt, index: 8)
            let full = columnText(stmt, index: 9)
            var sig: ImageSignature?
            if let decoded = decodeSignatureColumn(stmt, index: 10),
               !decoded.isCorrupt,
               !decoded.isSkippedICloud
            {
                sig = decoded
            }
            results[assetID] = CachedAssetRecord(
                assetID: assetID,
                modificationTimestamp: cachedMod,
                byteSize: cachedSize,
                pixelWidth: width,
                pixelHeight: height,
                duration: duration,
                filename: filename,
                uti: uti,
                partialSHA256: partial,
                fullSHA256: full,
                signature: sig
            )
        }
        return results
    }

    public func upsert(
        assetID: String,
        modificationTimestamp: Double,
        byteSize: Int64,
        pixelWidth: Int = 0,
        pixelHeight: Int = 0,
        duration: Double = 0,
        filename: String? = nil,
        uti: String? = nil,
        partialSHA256: String?,
        fullSHA256: String?,
        signature: ImageSignature?
    ) throws {
        try executeSingleUpsert(CacheUpsertEntry(
            assetID: assetID,
            modificationTimestamp: modificationTimestamp,
            byteSize: byteSize,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            duration: duration,
            filename: filename,
            uti: uti,
            partialSHA256: partialSHA256,
            fullSHA256: fullSHA256,
            signature: signature
        ))
    }

    public func upsertBatch(_ entries: [CacheUpsertEntry]) throws {
        guard let db, !entries.isEmpty else { return }
        if sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) != SQLITE_OK {
            throw HashCacheError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        do {
            for entry in entries {
                try executeSingleUpsert(entry)
            }
            if sqlite3_exec(db, "COMMIT;", nil, nil, nil) != SQLITE_OK {
                throw HashCacheError.sqlFailed(String(cString: sqlite3_errmsg(db)))
            }
        } catch {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw error
        }
    }

    /// Empties all cached perceptual and cryptographic hashes and reclaims SQLite WAL disk space.
    public func clearAll() throws {
        guard let db else { return }
        if sqlite3_exec(db, "DELETE FROM asset_hashes;", nil, nil, nil) != SQLITE_OK {
            throw HashCacheError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        _ = sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
        _ = sqlite3_exec(db, "VACUUM;", nil, nil, nil)
    }

    /// Prunes stale Apple Photos cache rows (non-filesystem asset_ids) that no longer exist in the active library,
    /// keeping local-folder path entries (prefixed with `/`) untouched.
    public func pruneOrphanedPhotosRows(keepingIDs validPhotoIDs: Set<String>) throws -> Int {
        guard let db, !validPhotoIDs.isEmpty else { return 0 }
        var staleIDs: [String] = []
        var scanStmt: OpaquePointer?
        let scanSQL = "SELECT asset_id FROM asset_hashes WHERE asset_id NOT LIKE '/%';"
        guard sqlite3_prepare_v2(db, scanSQL, -1, &scanStmt, nil) == SQLITE_OK else {
            throw HashCacheError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        while sqlite3_step(scanStmt) == SQLITE_ROW {
            if let id = columnText(scanStmt, index: 0), !validPhotoIDs.contains(id) {
                staleIDs.append(id)
            }
        }
        sqlite3_finalize(scanStmt)
        guard !staleIDs.isEmpty else { return 0 }

        var delStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM asset_hashes WHERE asset_id = ?1;", -1, &delStmt, nil) == SQLITE_OK else {
            throw HashCacheError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(delStmt) }

        if sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) != SQLITE_OK {
            throw HashCacheError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        do {
            for id in staleIDs {
                sqlite3_reset(delStmt)
                sqlite3_clear_bindings(delStmt)
                bindText(delStmt, index: 1, value: id)
                guard sqlite3_step(delStmt) == SQLITE_DONE else {
                    throw HashCacheError.sqlFailed(String(cString: sqlite3_errmsg(db)))
                }
            }
            if sqlite3_exec(db, "COMMIT;", nil, nil, nil) != SQLITE_OK {
                throw HashCacheError.sqlFailed(String(cString: sqlite3_errmsg(db)))
            }
        } catch {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw error
        }
        return staleIDs.count
    }

    /// Returns the persisted row count and combined SQLite + WAL disk footprint in bytes.
    public func stats() -> (rowCount: Int, diskBytes: Int64) {
        var rows = 0
        if let db {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM asset_hashes;", -1, &stmt, nil) == SQLITE_OK {
                if sqlite3_step(stmt) == SQLITE_ROW {
                    rows = Int(sqlite3_column_int64(stmt, 0))
                }
                sqlite3_finalize(stmt)
            }
        }
        var totalBytes: Int64 = 0
        for suffix in ["", "-wal", "-shm"] {
            let path = databaseFileURL.path + suffix
            if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
               let size = attrs[.size] as? NSNumber
            {
                totalBytes += size.int64Value
            }
        }
        return (rows, totalBytes)
    }

    private func executeSingleUpsert(_ entry: CacheUpsertEntry) throws {
        guard let db, let stmt = upsertStmt else { return }
        let safeSignature: ImageSignature? = {
            guard let sig = entry.signature, !sig.isCorrupt, !sig.isSkippedICloud else { return nil }
            return sig
        }()

        // Never insert an empty/poisoned row when decode failed or iCloud download was skipped.
        if safeSignature == nil && entry.partialSHA256 == nil && entry.fullSHA256 == nil {
            return
        }

        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        defer { sqlite3_reset(stmt) }

        bindText(stmt, index: 1, value: entry.assetID)
        sqlite3_bind_double(stmt, index: 2, value: entry.modificationTimestamp)
        sqlite3_bind_int64(stmt, 3, entry.byteSize)
        sqlite3_bind_int64(stmt, 4, Int64(entry.pixelWidth))
        sqlite3_bind_int64(stmt, 5, Int64(entry.pixelHeight))
        sqlite3_bind_double(stmt, index: 6, value: entry.duration)
        bindOptionalText(stmt, index: 7, value: entry.filename)
        bindOptionalText(stmt, index: 8, value: entry.uti)
        bindOptionalText(stmt, index: 9, value: entry.partialSHA256)
        bindOptionalText(stmt, index: 10, value: entry.fullSHA256)

        if let safeSignature {
            let encoded = Self.encodeSignatureBinary(safeSignature)
            bindData(stmt, index: 11, data: encoded)
        } else {
            sqlite3_bind_null(stmt, 11)
        }

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw HashCacheError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func sqlite3_bind_double(_ stmt: OpaquePointer?, index: Int32, value: Double) {
        _ = SQLite3.sqlite3_bind_double(stmt, index, value)
    }

    private func bindText(_ stmt: OpaquePointer?, index: Int32, value: String) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = value.withCString { cStr in
            sqlite3_bind_text(stmt, index, cStr, -1, transient)
        }
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, index: Int32, value: String?) {
        if let value {
            bindText(stmt, index: index, value: value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindData(_ stmt: OpaquePointer?, index: Int32, data: Data) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        data.withUnsafeBytes { rawBuf in
            _ = sqlite3_bind_blob(stmt, index, rawBuf.baseAddress, Int32(data.count), transient)
        }
    }

    private func columnText(_ stmt: OpaquePointer?, index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, index)
        else { return nil }
        return String(cString: ptr)
    }

    /// Decodes a signature column directly from SQLite's page buffer without copying APD1 blobs into intermediate Data.
    private func decodeSignatureColumn(_ stmt: OpaquePointer?, index: Int32) -> ImageSignature? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_blob(stmt, index)
        else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0 else { return nil }
        let raw = UnsafeRawBufferPointer(start: ptr, count: count)
        if count >= 12,
           raw[0] == 0x41, raw[1] == 0x50, raw[2] == 0x44, raw[3] == 0x31
        {
            return Self.decodeSignatureBinaryBuffer(raw)
        }
        let blob = Data(bytes: ptr, count: count)
        return try? decoder.decode(ImageSignature.self, from: blob)
    }

    // MARK: - Compact Little-Endian Binary Signature Codec ("APD1") with Legacy JSON Fallback

    private static let binaryMagic: [UInt8] = [0x41, 0x50, 0x44, 0x31] // "APD1"

    /// Encodes an `ImageSignature` into a compact binary blob (~108 B for standard photos vs ~430 B JSON,
    /// and raw little-endian float bytes for Apple Vision embeddings with zero Base64 overhead).
    public static func encodeSignatureBinary(_ sig: ImageSignature) -> Data {
        let pCount = Int(sig.pCount)
        let dCount = Int(sig.dCount)
        let wCount = Int(sig.wCount)
        let vCount = min(255, sig.visionPrints.count)
        let vfCount = min(255, sig.videoRotationalFrameHashes.count)
        var flags: UInt8 = 0
        if sig.isCorrupt { flags |= 0x01 }
        if sig.isSkippedICloud { flags |= 0x02 }

        var capacity = 12 + (pCount + dCount + wCount) * 8
        for i in 0..<vCount { capacity += 4 + sig.visionPrints[i].count }
        for i in 0..<vfCount { capacity += 1 + sig.videoRotationalFrameHashes[i].count * 8 }

        var data = Data()
        data.reserveCapacity(capacity)
        data.append(contentsOf: binaryMagic)
        data.append(flags)
        data.append(UInt8(pCount))
        data.append(UInt8(dCount))
        data.append(UInt8(wCount))
        data.append(UInt8(vCount))
        data.append(UInt8(vfCount))
        data.append(0)
        data.append(0)

        func appendUInt64(_ val: UInt64) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendUInt32(_ val: UInt32) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        for i in 0..<pCount { appendUInt64(sig.pTuple[i]) }
        for i in 0..<dCount { appendUInt64(sig.dTuple[i]) }
        for i in 0..<wCount { appendUInt64(sig.wTuple[i]) }

        for i in 0..<vCount {
            let printData = sig.visionPrints[i]
            appendUInt32(UInt32(printData.count))
            data.append(printData)
        }

        for i in 0..<vfCount {
            let rotList = sig.videoRotationalFrameHashes[i]
            let rCount = min(255, rotList.count)
            data.append(UInt8(rCount))
            for r in 0..<rCount {
                appendUInt64(rotList[r])
            }
        }
        return data
    }

    /// Decodes either compact `APD1` binary blobs or legacy `v1.0.0–v1.0.4` JSON blobs.
    public static func decodeSignature(_ blob: Data, decoder: JSONDecoder = JSONDecoder()) -> ImageSignature? {
        if blob.count >= 12 {
            let decoded: ImageSignature? = blob.withUnsafeBytes { raw in
                guard raw.count >= 12,
                      raw[0] == 0x41, raw[1] == 0x50, raw[2] == 0x44, raw[3] == 0x31
                else { return nil }
                return decodeSignatureBinaryBuffer(raw)
            }
            if let decoded { return decoded }
        }
        return try? decoder.decode(ImageSignature.self, from: blob)
    }

    private static func decodeSignatureBinaryBuffer(_ raw: UnsafeRawBufferPointer) -> ImageSignature? {
        let len = raw.count
        guard len >= 12, let base = raw.baseAddress else { return nil }
        let flags = raw[4]
        let pCount = Int(raw[5])
        let dCount = Int(raw[6])
        let wCount = Int(raw[7])
        let vCount = Int(raw[8])
        let vfCount = Int(raw[9])

        var offset = 12
        @inline(__always)
        func readUInt64() -> UInt64? {
            guard len - offset >= 8 else { return nil }
            var val: UInt64 = 0
            withUnsafeMutableBytes(of: &val) { dst in
                dst.copyMemory(from: UnsafeRawBufferPointer(start: base.advanced(by: offset), count: 8))
            }
            offset &+= 8
            return UInt64(littleEndian: val)
        }
        @inline(__always)
        func readUInt32() -> UInt32? {
            guard len - offset >= 4 else { return nil }
            var val: UInt32 = 0
            withUnsafeMutableBytes(of: &val) { dst in
                dst.copyMemory(from: UnsafeRawBufferPointer(start: base.advanced(by: offset), count: 4))
            }
            offset &+= 4
            return UInt32(littleEndian: val)
        }

        var pTuple = SIMD4<UInt64>.zero
        for i in 0..<pCount {
            guard let v = readUInt64() else { return nil }
            if i < 4 { pTuple[i] = v }
        }

        var dTuple = SIMD4<UInt64>.zero
        for i in 0..<dCount {
            guard let v = readUInt64() else { return nil }
            if i < 4 { dTuple[i] = v }
        }

        var wTuple = SIMD4<UInt64>.zero
        for i in 0..<wCount {
            guard let v = readUInt64() else { return nil }
            if i < 4 { wTuple[i] = v }
        }

        var visionPrints: [Data] = []
        if vCount > 0 {
            visionPrints.reserveCapacity(vCount)
            for _ in 0..<vCount {
                guard let byteLen = readUInt32() else { return nil }
                let count = Int(byteLen)
                guard count >= 0, count <= len - offset else { return nil }
                let chunk = Data(bytes: base.advanced(by: offset), count: count)
                offset &+= count
                visionPrints.append(chunk)
            }
        }

        var videoRotational: [[UInt64]] = []
        var videoPrimary: [UInt64] = []
        if vfCount > 0 {
            videoRotational.reserveCapacity(vfCount)
            videoPrimary.reserveCapacity(vfCount)
            for _ in 0..<vfCount {
                guard offset < len else { return nil }
                let rCount = Int(raw[offset])
                offset &+= 1
                var rots: [UInt64] = []
                rots.reserveCapacity(rCount)
                for _ in 0..<rCount {
                    guard let v = readUInt64() else { return nil }
                    rots.append(v)
                }
                videoRotational.append(rots)
                if let first = rots.first {
                    videoPrimary.append(first)
                }
            }
        }

        return ImageSignature(
            pTuple: pTuple,
            pCount: UInt8(min(4, pCount)),
            dTuple: dTuple,
            dCount: UInt8(min(4, dCount)),
            wTuple: wTuple,
            wCount: UInt8(min(4, wCount)),
            visionPrints: visionPrints,
            videoFrameHashes: videoPrimary,
            videoRotationalFrameHashes: videoRotational,
            isCorrupt: (flags & 0x01) != 0,
            isSkippedICloud: (flags & 0x02) != 0
        )
    }
}
