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
    public let partialSHA256: String?
    public let fullSHA256: String?
    public let signature: ImageSignature?
}

/// Persistent SQLite3 WAL cache keyed by (asset_id, mod_timestamp, byte_size).
/// All queries use parameterized sqlite3_bind_* calls to prevent SQL injection on arbitrary filenames.
public actor HashCacheStore {
    nonisolated(unsafe) private var db: OpaquePointer?

    public static func defaultDatabaseURL() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let dir = base.appendingPathComponent("ApplePhotosDedupe", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("hash_cache_v1.sqlite")
    }

    public init(databaseURL: URL? = nil) throws {
        let targetURL = try databaseURL ?? Self.defaultDatabaseURL()
        try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(targetURL.path, &handle, flags, nil) != SQLITE_OK {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            if let handle { sqlite3_close(handle) }
            throw HashCacheError.openFailed(msg)
        }
        self.db = handle

        let bootstrapSQL = """
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        CREATE TABLE IF NOT EXISTS asset_hashes (
            asset_id TEXT PRIMARY KEY NOT NULL,
            mod_timestamp REAL NOT NULL,
            byte_size INTEGER NOT NULL,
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
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    public func lookup(assetID: String, modificationTimestamp: Double, byteSize: Int64) throws -> CachedAssetRecord? {
        guard let db else { return nil }
        let sql = """
        SELECT mod_timestamp, byte_size, partial_sha256, full_sha256, signature_json
        FROM asset_hashes
        WHERE asset_id = ?1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw HashCacheError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, index: 1, value: assetID)

        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return nil
        }

        let cachedMod = sqlite3_column_double(stmt, 0)
        let cachedSize = sqlite3_column_int64(stmt, 1)
        // Invalidate when modification timestamp or byte size changed.
        guard abs(cachedMod - modificationTimestamp) < 0.001, cachedSize == byteSize else {
            return nil
        }

        let partial = columnText(stmt, index: 2)
        let full = columnText(stmt, index: 3)
        var sig: ImageSignature?
        if let blob = columnData(stmt, index: 4) {
            sig = try? JSONDecoder().decode(ImageSignature.self, from: blob)
        }

        return CachedAssetRecord(
            assetID: assetID,
            modificationTimestamp: cachedMod,
            byteSize: cachedSize,
            partialSHA256: partial,
            fullSHA256: full,
            signature: sig
        )
    }

    public func upsert(
        assetID: String,
        modificationTimestamp: Double,
        byteSize: Int64,
        partialSHA256: String?,
        fullSHA256: String?,
        signature: ImageSignature?
    ) throws {
        guard let db else { return }
        let sql = """
        INSERT INTO asset_hashes (asset_id, mod_timestamp, byte_size, partial_sha256, full_sha256, signature_json)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6)
        ON CONFLICT(asset_id) DO UPDATE SET
            mod_timestamp = excluded.mod_timestamp,
            byte_size = excluded.byte_size,
            partial_sha256 = COALESCE(excluded.partial_sha256, asset_hashes.partial_sha256),
            full_sha256 = COALESCE(excluded.full_sha256, asset_hashes.full_sha256),
            signature_json = COALESCE(excluded.signature_json, asset_hashes.signature_json);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw HashCacheError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, index: 1, value: assetID)
        sqlite3_bind_double(stmt, 2, modificationTimestamp)
        sqlite3_bind_int64(stmt, 3, byteSize)
        bindOptionalText(stmt, index: 4, value: partialSHA256)
        bindOptionalText(stmt, index: 5, value: fullSHA256)

        if let signature, let encoded = try? JSONEncoder().encode(signature) {
            bindData(stmt, index: 6, data: encoded)
        } else {
            sqlite3_bind_null(stmt, 6)
        }

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw HashCacheError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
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

    private func columnData(_ stmt: OpaquePointer?, index: Int32) -> Data? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_blob(stmt, index)
        else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        return Data(bytes: ptr, count: count)
    }
}
