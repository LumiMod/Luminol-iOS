import Foundation
import SQLite3

/// Thread-safe, zero-dependency SQLite3 WAL database backing the offline-first Luminol photo library.
/// Stores asset catalog, EXIF/GPS JSON, Favorites & custom Collections, download state,
/// persistent thumbnail flags, and camera reconciliation history.
final class LibraryDatabase: @unchecked Sendable {
    static let shared = LibraryDatabase(url: LocalMediaVault.shared.rootURL.appendingPathComponent("library.sqlite"))

    private let dbURL: URL
    private let queue = DispatchQueue(label: "com.lumimod.luminol.library.db", qos: .userInitiated)
    private var db: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL) {
        self.dbURL = url
        queue.sync {
            openAndMigrate()
        }
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    // MARK: - Open & Schema Migration

    private func openAndMigrate() {
        let dir = dbURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        guard sqlite3_open_v2(
            dbURL.path,
            &db,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            self.db = nil
            return
        }

        exec("PRAGMA journal_mode = WAL;")
        exec("PRAGMA foreign_keys = ON;")
        exec("PRAGMA synchronous = NORMAL;")
        exec("PRAGMA busy_timeout = 3000;")

        let schemaVersion = queryInt("PRAGMA user_version;")
        if schemaVersion < 1 {
            exec("""
                CREATE TABLE IF NOT EXISTS assets (
                    asset_hash TEXT PRIMARY KEY,
                    content_sha256 TEXT,
                    dir_name TEXT NOT NULL,
                    stem TEXT NOT NULL,
                    media_type INTEGER NOT NULL,
                    is_hsp INTEGER NOT NULL DEFAULT 0,
                    jpg_size INTEGER NOT NULL DEFAULT 0,
                    raw_size INTEGER NOT NULL DEFAULT 0,
                    capture_wall_clock TEXT NOT NULL,
                    exif_json BLOB,
                    has_gps INTEGER NOT NULL DEFAULT 0,
                    is_protected INTEGER NOT NULL DEFAULT 0,
                    has_persistent_thumb INTEGER NOT NULL DEFAULT 0,
                    vault_copy_state INTEGER NOT NULL DEFAULT 0,
                    vault_rel_path TEXT,
                    vault_kind INTEGER NOT NULL DEFAULT 0,
                    downloaded_to_photos INTEGER NOT NULL DEFAULT 0,
                    ph_asset_local_id TEXT,
                    downloaded_at REAL,
                    camera_status INTEGER NOT NULL DEFAULT 0,
                    last_slot_index INTEGER NOT NULL DEFAULT 0,
                    last_camera_id TEXT,
                    last_seen_at REAL,
                    deleted_detected_at REAL,
                    is_favorited INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX IF NOT EXISTS idx_assets_camera_slot ON assets(camera_status, last_slot_index);
                CREATE INDEX IF NOT EXISTS idx_assets_local ON assets(downloaded_to_photos, vault_copy_state);
                CREATE INDEX IF NOT EXISTS idx_assets_wallclock ON assets(capture_wall_clock);
                CREATE INDEX IF NOT EXISTS idx_assets_sec_match ON assets(dir_name, stem, capture_wall_clock, jpg_size);

                CREATE TABLE IF NOT EXISTS collections (
                    id TEXT PRIMARY KEY,
                    kind INTEGER NOT NULL,
                    title TEXT NOT NULL,
                    cover_asset_hash TEXT,
                    sort_mode INTEGER NOT NULL DEFAULT 0,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                );

                CREATE TABLE IF NOT EXISTS collection_items (
                    collection_id TEXT NOT NULL,
                    asset_hash TEXT NOT NULL,
                    added_at REAL NOT NULL,
                    manual_rank REAL NOT NULL,
                    PRIMARY KEY (collection_id, asset_hash),
                    FOREIGN KEY (collection_id) REFERENCES collections(id) ON DELETE CASCADE,
                    FOREIGN KEY (asset_hash) REFERENCES assets(asset_hash) ON DELETE CASCADE
                );
                CREATE INDEX IF NOT EXISTS idx_ci_rank ON collection_items(collection_id, manual_rank);
                CREATE INDEX IF NOT EXISTS idx_ci_hash ON collection_items(asset_hash);

                PRAGMA user_version = 1;
            """)
        }

        // P1-6: Reset any stale in-flight `.downloading` (2) rows left behind after app kill -> `.queued` (1)
        exec("UPDATE assets SET vault_copy_state = \(LocalCopyState.queued.rawValue) WHERE vault_copy_state = \(LocalCopyState.downloading.rawValue);")

        // Ensure built-in Favorites collection always exists
        let now = Date().timeIntervalSince1970
        let sql = """
            INSERT OR IGNORE INTO collections (id, kind, title, sort_mode, created_at, updated_at)
            VALUES (?, ?, ?, 0, ?, ?);
        """
        withStmt(sql) { stmt in
            bindText(stmt, 1, PhotoCollection.favoritesID)
            sqlite3_bind_int(stmt, 2, Int32(CollectionKind.favorites.rawValue))
            bindText(stmt, 3, "Favorites")
            sqlite3_bind_double(stmt, 4, now)
            sqlite3_bind_double(stmt, 5, now)
            sqlite3_step(stmt)
        }
    }

    // MARK: - Asset Queries

    func loadAllAssets() -> [LibraryAsset] {
        queue.sync {
            let counts = loadCollectionCountsLocked()
            let sql = """
                SELECT asset_hash, content_sha256, dir_name, stem, media_type, is_hsp,
                       jpg_size, raw_size, capture_wall_clock, has_gps, is_protected,
                       has_persistent_thumb, vault_copy_state, vault_rel_path, vault_kind,
                       downloaded_to_photos, ph_asset_local_id, downloaded_at,
                       camera_status, last_slot_index, last_camera_id, last_seen_at,
                       deleted_detected_at, is_favorited
                FROM assets;
            """
            var out: [LibraryAsset] = []
            withStmt(sql) { stmt in
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let asset = readAssetRow(stmt, collectionCounts: counts)
                    out.append(asset)
                }
            }
            out.sort(by: LibraryAsset.compareCaptureDesc)
            return out
        }
    }

    func asset(for hash: String) -> LibraryAsset? {
        queue.sync {
            let counts = loadCollectionCountsLocked()
            let sql = """
                SELECT asset_hash, content_sha256, dir_name, stem, media_type, is_hsp,
                       jpg_size, raw_size, capture_wall_clock, has_gps, is_protected,
                       has_persistent_thumb, vault_copy_state, vault_rel_path, vault_kind,
                       downloaded_to_photos, ph_asset_local_id, downloaded_at,
                       camera_status, last_slot_index, last_camera_id, last_seen_at,
                       deleted_detected_at, is_favorited
                FROM assets WHERE asset_hash = ? LIMIT 1;
            """
            var found: LibraryAsset?
            withStmt(sql) { stmt in
                bindText(stmt, 1, hash)
                if sqlite3_step(stmt) == SQLITE_ROW {
                    found = readAssetRow(stmt, collectionCounts: counts)
                }
            }
            return found
        }
    }

    // MARK: - EXIF Metadata

    func upsertAssetMetadata(assetHash: String, exif: PhotoExifMetadata) {
        queue.async {
            guard let data = try? JSONEncoder().encode(exif) else { return }
            let sql = """
                UPDATE assets
                SET exif_json = ?, has_gps = CASE WHEN ? = 1 THEN 1 ELSE has_gps END
                WHERE asset_hash = ?;
            """
            self.withStmt(sql) { stmt in
                data.withUnsafeBytes { raw in
                    sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(raw.count), self.transient)
                }
                sqlite3_bind_int(stmt, 2, exif.hasGPS ? 1 : 0)
                self.bindText(stmt, 3, assetHash)
                sqlite3_step(stmt)
            }
        }
    }

    func loadExif(assetHash: String) -> PhotoExifMetadata? {
        queue.sync {
            var meta: PhotoExifMetadata?
            withStmt("SELECT exif_json FROM assets WHERE asset_hash = ? LIMIT 1;") { stmt in
                bindText(stmt, 1, assetHash)
                if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_blob(stmt, 0) {
                    let len = Int(sqlite3_column_bytes(stmt, 0))
                    if len > 0 {
                        let data = Data(bytes: ptr, count: len)
                        meta = try? JSONDecoder().decode(PhotoExifMetadata.self, from: data)
                    }
                }
            }
            return meta
        }
    }

    // MARK: - Thumbnails, Vault Copies & Photos Downloads

    func markPersistentThumb(assetHash: String, hasThumb: Bool) {
        queue.async {
            self.withStmt("UPDATE assets SET has_persistent_thumb = ? WHERE asset_hash = ?;") { stmt in
                sqlite3_bind_int(stmt, 1, hasThumb ? 1 : 0)
                self.bindText(stmt, 2, assetHash)
                sqlite3_step(stmt)
            }
        }
    }

    /// Clears `has_persistent_thumb` ONLY for camera-browsing assets that are NOT downloaded
    /// and NOT in any collection. Returns those hashes so caller can delete files safely.
    func clearAllCameraOnlyThumbFlags() -> [String] {
        queue.sync {
            var hashes: [String] = []
            guard exec("BEGIN IMMEDIATE;") else { return [] }
            let sel = """
                SELECT a.asset_hash FROM assets a
                WHERE a.has_persistent_thumb = 1
                  AND a.downloaded_to_photos = 0
                  AND a.vault_copy_state != ?
                  AND a.is_favorited = 0
                  AND NOT EXISTS (SELECT 1 FROM collection_items ci WHERE ci.asset_hash = a.asset_hash);
            """
            withStmt(sel) { stmt in
                sqlite3_bind_int(stmt, 1, Int32(LocalCopyState.ready.rawValue))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    hashes.append(colText(stmt, 0))
                }
            }
            var ok = true
            if !hashes.isEmpty {
                let upd = """
                    UPDATE assets SET has_persistent_thumb = 0
                    WHERE has_persistent_thumb = 1
                      AND downloaded_to_photos = 0
                      AND vault_copy_state != ?
                      AND is_favorited = 0
                      AND NOT EXISTS (SELECT 1 FROM collection_items ci WHERE ci.asset_hash = assets.asset_hash);
                """
                if !withStmt(upd, { stmt in
                    sqlite3_bind_int(stmt, 1, Int32(LocalCopyState.ready.rawValue))
                    if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                }) { ok = false }
            }
            exec(ok ? "COMMIT;" : "ROLLBACK;")
            return ok ? hashes : []
        }
    }

    func countOrphanedDeletedThumbs() -> Int {
        queue.sync {
            let sql = """
                SELECT COUNT(*) FROM assets a
                WHERE a.camera_status = ?
                  AND a.has_persistent_thumb = 1
                  AND a.downloaded_to_photos = 0
                  AND a.vault_copy_state != ?
                  AND a.is_favorited = 0
                  AND NOT EXISTS (SELECT 1 FROM collection_items ci WHERE ci.asset_hash = a.asset_hash);
            """
            var count = 0
            withStmt(sql) { stmt in
                sqlite3_bind_int(stmt, 1, Int32(CameraPresenceStatus.deletedOnCamera.rawValue))
                sqlite3_bind_int(stmt, 2, Int32(LocalCopyState.ready.rawValue))
                if sqlite3_step(stmt) == SQLITE_ROW {
                    count = Int(sqlite3_column_int(stmt, 0))
                }
            }
            return count
        }
    }

    func pruneOrphanedDeletedAssets() -> [String] {
        queue.sync {
            var hashes: [String] = []
            guard exec("BEGIN IMMEDIATE;") else { return [] }
            let sel = """
                SELECT a.asset_hash FROM assets a
                WHERE a.camera_status = ?
                  AND a.downloaded_to_photos = 0
                  AND a.vault_copy_state != ?
                  AND a.is_favorited = 0
                  AND NOT EXISTS (SELECT 1 FROM collection_items ci WHERE ci.asset_hash = a.asset_hash);
            """
            withStmt(sel) { stmt in
                sqlite3_bind_int(stmt, 1, Int32(CameraPresenceStatus.deletedOnCamera.rawValue))
                sqlite3_bind_int(stmt, 2, Int32(LocalCopyState.ready.rawValue))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    hashes.append(colText(stmt, 0))
                }
            }
            var ok = true
            if !hashes.isEmpty {
                let del = """
                    DELETE FROM assets
                    WHERE camera_status = ?
                      AND downloaded_to_photos = 0
                      AND vault_copy_state != ?
                      AND is_favorited = 0
                      AND NOT EXISTS (SELECT 1 FROM collection_items ci WHERE ci.asset_hash = assets.asset_hash);
                """
                if !withStmt(del, { stmt in
                    sqlite3_bind_int(stmt, 1, Int32(CameraPresenceStatus.deletedOnCamera.rawValue))
                    sqlite3_bind_int(stmt, 2, Int32(LocalCopyState.ready.rawValue))
                    if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                }) { ok = false }
            }
            exec(ok ? "COMMIT;" : "ROLLBACK;")
            return ok ? hashes : []
        }
    }

    func markDownloadedToPhotos(
        assetHash: String,
        phAssetLocalID: String?,
        vaultRelPath: String? = nil,
        vaultKind: VaultMediaKind? = nil,
        contentSHA256: String? = nil
    ) {
        queue.sync {
            let now = Date().timeIntervalSince1970
            // P0-1: Clear stale `.queued` (1) / `.downloading` (2) state once downloaded to Apple Photos!
            let sql = """
                UPDATE assets
                SET downloaded_to_photos = 1,
                    ph_asset_local_id = COALESCE(?, ph_asset_local_id),
                    downloaded_at = ?,
                    vault_rel_path = COALESCE(?, vault_rel_path),
                    vault_kind = CASE WHEN ? > 0 THEN ? ELSE vault_kind END,
                    vault_copy_state = CASE
                        WHEN ? IS NOT NULL THEN ?
                        WHEN vault_copy_state IN (1, 2) THEN 0
                        ELSE vault_copy_state
                    END,
                    content_sha256 = COALESCE(?, content_sha256)
                WHERE asset_hash = ?;
            """
            withStmt(sql) { stmt in
                bindOptionalText(stmt, 1, phAssetLocalID)
                sqlite3_bind_double(stmt, 2, now)
                bindOptionalText(stmt, 3, vaultRelPath)
                let k = Int32((vaultKind ?? .none).rawValue)
                sqlite3_bind_int(stmt, 4, k)
                sqlite3_bind_int(stmt, 5, k)
                bindOptionalText(stmt, 6, vaultRelPath)
                sqlite3_bind_int(stmt, 7, Int32(LocalCopyState.ready.rawValue))
                bindOptionalText(stmt, 8, contentSHA256)
                bindText(stmt, 9, assetHash)
                sqlite3_step(stmt)
            }
        }
    }

    func updateVaultCopyState(
        assetHash: String,
        state: LocalCopyState,
        relPath: String? = nil,
        kind: VaultMediaKind? = nil,
        contentSHA256: String? = nil
    ) {
        queue.sync {
            let sql: String
            if state == .ready {
                sql = """
                    UPDATE assets
                    SET vault_copy_state = ?,
                        vault_rel_path = ?,
                        vault_kind = ?,
                        content_sha256 = COALESCE(?, content_sha256)
                    WHERE asset_hash = ?;
                """
                withStmt(sql) { stmt in
                    sqlite3_bind_int(stmt, 1, Int32(state.rawValue))
                    bindOptionalText(stmt, 2, relPath)
                    sqlite3_bind_int(stmt, 3, Int32((kind ?? .none).rawValue))
                    bindOptionalText(stmt, 4, contentSHA256)
                    bindText(stmt, 5, assetHash)
                    sqlite3_step(stmt)
                }
            } else if state == .none {
                sql = """
                    UPDATE assets
                    SET vault_copy_state = 0, vault_rel_path = NULL, vault_kind = 0
                    WHERE asset_hash = ?;
                """
                withStmt(sql) { stmt in
                    bindText(stmt, 1, assetHash)
                    sqlite3_step(stmt)
                }
            } else {
                sql = "UPDATE assets SET vault_copy_state = ? WHERE asset_hash = ?;"
                withStmt(sql) { stmt in
                    sqlite3_bind_int(stmt, 1, Int32(state.rawValue))
                    bindText(stmt, 2, assetHash)
                    sqlite3_step(stmt)
                }
            }
        }
    }

    // MARK: - Collections & Favorites CRUD

    func loadCollections() -> [PhotoCollection] {
        queue.sync {
            // P2-14: Resolve fallback cover hash in SQL once per reload (never inside SwiftUI body!)
            let sql = """
                SELECT c.id, c.kind, c.title,
                       COALESCE(
                           CASE WHEN EXISTS (SELECT 1 FROM assets a0 WHERE a0.asset_hash = c.cover_asset_hash)
                                THEN c.cover_asset_hash ELSE NULL END,
                           (SELECT ci.asset_hash FROM collection_items ci
                            WHERE ci.collection_id = c.id
                            ORDER BY ci.added_at DESC, ci.asset_hash DESC
                            LIMIT 1)
                       ) AS effective_cover,
                       c.sort_mode, c.created_at, c.updated_at,
                       (SELECT COUNT(*) FROM collection_items ci WHERE ci.collection_id = c.id) AS cnt
                FROM collections c
                ORDER BY CASE WHEN c.kind = 1 THEN 0 ELSE 1 END, c.updated_at DESC;
            """
            var out: [PhotoCollection] = []
            withStmt(sql) { stmt in
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let id = colText(stmt, 0)
                    let kind = CollectionKind(rawValue: Int(sqlite3_column_int(stmt, 1))) ?? .userAlbum
                    let title = colText(stmt, 2)
                    let cover = colOptionalText(stmt, 3)
                    let sortMode = CollectionSortMode(rawValue: Int(sqlite3_column_int(stmt, 4))) ?? .captureDesc
                    let created = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))
                    let updated = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6))
                    let count = Int(sqlite3_column_int(stmt, 7))
                    out.append(PhotoCollection(
                        id: id,
                        kind: kind,
                        title: title,
                        coverAssetHash: cover,
                        sortMode: sortMode,
                        createdAt: created,
                        updatedAt: updated,
                        itemCount: count
                    ))
                }
            }
            return out
        }
    }

    func loadCollectionAssetHashes(collectionID: String, sortMode: CollectionSortMode) -> [String] {
        queue.sync {
            let orderBy: String
            switch sortMode {
            case .captureDesc: orderBy = "a.capture_wall_clock DESC, a.dir_name DESC, a.stem DESC, a.asset_hash DESC"
            case .captureAsc:  orderBy = "a.capture_wall_clock ASC, a.dir_name ASC, a.stem ASC, a.asset_hash ASC"
            case .addedDesc:   orderBy = "ci.added_at DESC, a.asset_hash DESC"
            case .manual:      orderBy = "ci.manual_rank ASC, ci.added_at DESC"
            }
            let sql = """
                SELECT ci.asset_hash
                FROM collection_items ci
                JOIN assets a ON a.asset_hash = ci.asset_hash
                WHERE ci.collection_id = ?
                ORDER BY \(orderBy);
            """
            var out: [String] = []
            withStmt(sql) { stmt in
                bindText(stmt, 1, collectionID)
                while sqlite3_step(stmt) == SQLITE_ROW {
                    out.append(colText(stmt, 0))
                }
            }
            return out
        }
    }

    func loadCollectionsForAsset(assetHash: String) -> Set<String> {
        queue.sync {
            var set: Set<String> = []
            withStmt("SELECT collection_id FROM collection_items WHERE asset_hash = ?;") { stmt in
                bindText(stmt, 1, assetHash)
                while sqlite3_step(stmt) == SQLITE_ROW {
                    set.insert(colText(stmt, 0))
                }
            }
            return set
        }
    }

    func createCollection(title: String) -> PhotoCollection {
        queue.sync {
            let id = "col.\(UUID().uuidString.lowercased())"
            let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let finalTitle = cleanTitle.isEmpty ? "Untitled" : cleanTitle
            let now = Date().timeIntervalSince1970
            withStmt("""
                INSERT INTO collections (id, kind, title, sort_mode, created_at, updated_at)
                VALUES (?, ?, ?, 0, ?, ?);
            """) { stmt in
                bindText(stmt, 1, id)
                sqlite3_bind_int(stmt, 2, Int32(CollectionKind.userAlbum.rawValue))
                bindText(stmt, 3, finalTitle)
                sqlite3_bind_double(stmt, 4, now)
                sqlite3_bind_double(stmt, 5, now)
                sqlite3_step(stmt)
            }
            return PhotoCollection(
                id: id,
                kind: .userAlbum,
                title: finalTitle,
                coverAssetHash: nil,
                sortMode: .captureDesc,
                createdAt: Date(timeIntervalSince1970: now),
                updatedAt: Date(timeIntervalSince1970: now),
                itemCount: 0
            )
        }
    }

    func renameCollection(id: String, title: String) {
        guard id != PhotoCollection.favoritesID else { return }
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        queue.sync {
            withStmt("UPDATE collections SET title = ?, updated_at = ? WHERE id = ?;") { stmt in
                bindText(stmt, 1, clean)
                sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
                bindText(stmt, 3, id)
                sqlite3_step(stmt)
            }
        }
    }

    func deleteCollection(id: String) {
        guard id != PhotoCollection.favoritesID else { return }
        queue.sync {
            guard exec("BEGIN IMMEDIATE;") else { return }
            var ok = true
            if !withStmt("DELETE FROM collections WHERE id = ?;", { stmt in
                bindText(stmt, 1, id)
                if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
            }) { ok = false }
            // P0-1: Clear orphaned `.queued` state for assets no longer in Favorites or any Collection!
            if !withStmt("""
                UPDATE assets SET vault_copy_state = 0
                WHERE vault_copy_state = ?
                  AND is_favorited = 0
                  AND NOT EXISTS (SELECT 1 FROM collection_items ci WHERE ci.asset_hash = assets.asset_hash);
            """, { stmt in
                sqlite3_bind_int(stmt, 1, Int32(LocalCopyState.queued.rawValue))
                if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
            }) { ok = false }
            exec(ok ? "COMMIT;" : "ROLLBACK;")
        }
    }

    func updateCollectionSort(id: String, mode: CollectionSortMode) {
        queue.sync {
            withStmt("UPDATE collections SET sort_mode = ?, updated_at = ? WHERE id = ?;") { stmt in
                sqlite3_bind_int(stmt, 1, Int32(mode.rawValue))
                sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
                bindText(stmt, 3, id)
                sqlite3_step(stmt)
            }
        }
    }

    func setCollectionCover(id: String, assetHash: String?) {
        queue.sync {
            withStmt("UPDATE collections SET cover_asset_hash = ?, updated_at = ? WHERE id = ?;") { stmt in
                bindOptionalText(stmt, 1, assetHash)
                sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
                bindText(stmt, 3, id)
                sqlite3_step(stmt)
            }
        }
    }

    func reorderCollectionItem(collectionID: String, assetHash: String, newRank: Double) {
        queue.sync {
            withStmt("UPDATE collection_items SET manual_rank = ? WHERE collection_id = ? AND asset_hash = ?;") { stmt in
                sqlite3_bind_double(stmt, 1, newRank)
                bindText(stmt, 2, collectionID)
                bindText(stmt, 3, assetHash)
                sqlite3_step(stmt)
            }
        }
    }

    @discardableResult
    func toggleFavorite(assetHash: String) -> Bool {
        queue.sync {
            guard exec("BEGIN IMMEDIATE;") else { return false }
            var currentlyFav = false
            var selectOK = true
            if !withStmt("SELECT 1 FROM collection_items WHERE collection_id = ? AND asset_hash = ? LIMIT 1;", { stmt in
                bindText(stmt, 1, PhotoCollection.favoritesID)
                bindText(stmt, 2, assetHash)
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_ROW {
                    currentlyFav = true
                } else if rc != SQLITE_DONE {
                    selectOK = false
                }
            }) || !selectOK {
                exec("ROLLBACK;")
                return false
            }
            let now = Date().timeIntervalSince1970
            var ok = true
            if currentlyFav {
                if !withStmt("DELETE FROM collection_items WHERE collection_id = ? AND asset_hash = ?;", { stmt in
                    bindText(stmt, 1, PhotoCollection.favoritesID)
                    bindText(stmt, 2, assetHash)
                    if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                }) { ok = false }
                if !withStmt("UPDATE assets SET is_favorited = 0 WHERE asset_hash = ?;", { stmt in
                    bindText(stmt, 1, assetHash)
                    if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                }) { ok = false }
                if !withStmt("UPDATE collections SET updated_at = ? WHERE id = ?;", { stmt in
                    sqlite3_bind_double(stmt, 1, now)
                    bindText(stmt, 2, PhotoCollection.favoritesID)
                    if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                }) { ok = false }
                exec(ok ? "COMMIT;" : "ROLLBACK;")
                return ok ? false : currentlyFav
            } else {
                let nextRank = maxManualRankLocked(collectionID: PhotoCollection.favoritesID) + 1000.0
                if !withStmt("""
                    INSERT OR IGNORE INTO collection_items (collection_id, asset_hash, added_at, manual_rank)
                    VALUES (?, ?, ?, ?);
                """, { stmt in
                    bindText(stmt, 1, PhotoCollection.favoritesID)
                    bindText(stmt, 2, assetHash)
                    sqlite3_bind_double(stmt, 3, now)
                    sqlite3_bind_double(stmt, 4, nextRank)
                    if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                }) { ok = false }
                if !withStmt("UPDATE assets SET is_favorited = 1 WHERE asset_hash = ?;", { stmt in
                    bindText(stmt, 1, assetHash)
                    if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                }) { ok = false }
                if !withStmt("UPDATE collections SET updated_at = ? WHERE id = ?;", { stmt in
                    sqlite3_bind_double(stmt, 1, now)
                    bindText(stmt, 2, PhotoCollection.favoritesID)
                    if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                }) { ok = false }
                exec(ok ? "COMMIT;" : "ROLLBACK;")
                return ok ? true : currentlyFav
            }
        }
    }

    func addAssets(_ hashes: [String], toCollection collectionID: String) {
        guard !hashes.isEmpty else { return }
        queue.sync {
            let now = Date().timeIntervalSince1970
            guard exec("BEGIN IMMEDIATE;") else { return }
            var ok = true
            var rank = maxManualRankLocked(collectionID: collectionID) + 1000.0
            for h in hashes {
                if !withStmt("""
                    INSERT OR IGNORE INTO collection_items (collection_id, asset_hash, added_at, manual_rank)
                    VALUES (?, ?, ?, ?);
                """, { stmt in
                    bindText(stmt, 1, collectionID)
                    bindText(stmt, 2, h)
                    sqlite3_bind_double(stmt, 3, now)
                    sqlite3_bind_double(stmt, 4, rank)
                    if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                }) { ok = false }
                rank += 1000.0
                if collectionID == PhotoCollection.favoritesID {
                    if !withStmt("UPDATE assets SET is_favorited = 1 WHERE asset_hash = ?;", { stmt in
                        bindText(stmt, 1, h)
                        if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                    }) { ok = false }
                }
            }
            if !withStmt("UPDATE collections SET updated_at = ? WHERE id = ?;", { stmt in
                sqlite3_bind_double(stmt, 1, now)
                bindText(stmt, 2, collectionID)
                if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
            }) { ok = false }
            exec(ok ? "COMMIT;" : "ROLLBACK;")
        }
    }

    func removeAssets(_ hashes: [String], fromCollection collectionID: String) {
        guard !hashes.isEmpty else { return }
        queue.sync {
            let now = Date().timeIntervalSince1970
            guard exec("BEGIN IMMEDIATE;") else { return }
            var ok = true
            for h in hashes {
                if !withStmt("DELETE FROM collection_items WHERE collection_id = ? AND asset_hash = ?;", { stmt in
                    bindText(stmt, 1, collectionID)
                    bindText(stmt, 2, h)
                    if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                }) { ok = false }
                if collectionID == PhotoCollection.favoritesID {
                    if !withStmt("UPDATE assets SET is_favorited = 0 WHERE asset_hash = ?;", { stmt in
                        bindText(stmt, 1, h)
                        if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                    }) { ok = false }
                }
            }
            if !withStmt("UPDATE collections SET updated_at = ? WHERE id = ?;", { stmt in
                sqlite3_bind_double(stmt, 1, now)
                bindText(stmt, 2, collectionID)
                if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
            }) { ok = false }
            exec(ok ? "COMMIT;" : "ROLLBACK;")
        }
    }

    // MARK: - Atomic Catalog Reconciliation (New / Deleted / Card-Swap Guard)

    func reconcileCatalog(
        liveItems: [CameraPhotoItem],
        scannedSlots: Set<Int>,
        cameraID: String
    ) -> ReconciliationResult {
        queue.sync {
            let now = Date().timeIntervalSince1970
            var existingHashes: Set<String> = []
            var prevSlotPresent: [Int: Set<String>] = [:]
            var secondaryIndex: [String: String] = [:] // secKey -> asset_hash
            var migratedHashIndex: [String: String] = [:] // computedHash -> canonical asset_hash

            // P1-3 / P2-10: Index migrated canonical hashes & restrict secondaryIndex to present/offline rows, rejecting ambiguity.
            var ambiguousSecKeys: Set<String> = []
            var ambiguousMigrated: Set<String> = []
            withStmt("SELECT asset_hash, dir_name, stem, media_type, capture_wall_clock, jpg_size, raw_size, camera_status, last_slot_index FROM assets;") { stmt in
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let h = colText(stmt, 0)
                    let dir = colText(stmt, 1)
                    let stem = colText(stmt, 2)
                    let mType = CameraMediaType(rawValue: UInt8(sqlite3_column_int(stmt, 3))) ?? .jpeg
                    let wc = colText(stmt, 4)
                    let jsz = UInt64(max(0, sqlite3_column_int64(stmt, 5)))
                    let rsz = UInt64(max(0, sqlite3_column_int64(stmt, 6)))
                    let st = Int(sqlite3_column_int(stmt, 7))
                    let slot = Int(sqlite3_column_int(stmt, 8))
                    existingHashes.insert(h)
                    let computed = PhotoAssetHash.compute(
                        dirName: dir,
                        stem: stem,
                        mediaType: mType,
                        jpgSize: jsz,
                        rawSize: rsz,
                        captureWallClock: wc
                    )
                    if computed != h {
                        if migratedHashIndex[computed] != nil {
                            ambiguousMigrated.insert(computed)
                            migratedHashIndex.removeValue(forKey: computed)
                        } else if !ambiguousMigrated.contains(computed) {
                            migratedHashIndex[computed] = h
                        }
                    }
                    if st == CameraPresenceStatus.presentOnCamera.rawValue {
                        prevSlotPresent[slot, default: []].insert(h)
                    }
                    if (st == CameraPresenceStatus.presentOnCamera.rawValue || st == CameraPresenceStatus.offline.rawValue), jsz > 0 {
                        let sk = PhotoAssetHash.secondaryMatchKey(dirName: dir, stem: stem, captureWallClock: wc, jpgSize: jsz)
                        if secondaryIndex[sk] != nil {
                            ambiguousSecKeys.insert(sk)
                            secondaryIndex.removeValue(forKey: sk)
                        } else if !ambiguousSecKeys.contains(sk) {
                            secondaryIndex[sk] = h
                        }
                    }
                }
            }

            // Deduplicate live items by assetHash (handles Dual-Slot Backup cleanly)
            var seenLiveByHash: [String: CameraPhotoItem] = [:]
            var liveHashesBySlot: [Int: Set<String>] = [:]
            for it in liveItems {
                let h = it.assetHash
                liveHashesBySlot[it.slotIndex, default: []].insert(h)
                if seenLiveByHash[h] == nil {
                    seenLiveByHash[h] = it
                }
            }

            var addedHashes: [String] = []
            var deletedHashes: [String] = []
            var hashAliases: [String: String] = [:]
            var differentCardDetected = false

            guard exec("BEGIN IMMEDIATE;") else {
                return ReconciliationResult(
                    addedHashes: [], deletedHashes: [],
                    differentCardDetected: false, pendingAutoCopyHashes: [], hashAliases: [:]
                )
            }
            var ok = true

            for (h, it) in seenLiveByHash {
                if existingHashes.contains(h) {
                    if !withStmt("""
                        UPDATE assets
                        SET camera_status = ?,
                            last_slot_index = ?,
                            last_camera_id = ?,
                            last_seen_at = ?,
                            deleted_detected_at = NULL,
                            is_protected = ?,
                            has_gps = CASE WHEN ? = 1 THEN 1 ELSE has_gps END
                        WHERE asset_hash = ?;
                    """, { stmt in
                        sqlite3_bind_int(stmt, 1, Int32(CameraPresenceStatus.presentOnCamera.rawValue))
                        sqlite3_bind_int(stmt, 2, Int32(it.slotIndex))
                        bindText(stmt, 3, cameraID)
                        sqlite3_bind_double(stmt, 4, now)
                        sqlite3_bind_int(stmt, 5, it.isProtected ? 1 : 0)
                        sqlite3_bind_int(stmt, 6, it.knownHasGPS ? 1 : 0)
                        bindText(stmt, 7, h)
                        if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                    }) { ok = false }
                } else {
                    // Secondary / migrated-hash match guard: e.g. user deleted only `.RW2` of a RAW+JPG pair on camera
                    let sk = PhotoAssetHash.secondaryMatchKey(
                        dirName: it.dirName,
                        stem: it.stem,
                        captureWallClock: it.captureWallClock,
                        jpgSize: UInt64(it.jpgSize)
                    )
                    if let prevHash = migratedHashIndex[h] ?? (it.jpgSize > 0 ? secondaryIndex[sk] : nil), prevHash != h {
                        // Keep existing logical asset's collections/downloads intact; alias cameraHash -> prevHash!
                        if !withStmt("""
                            UPDATE assets
                            SET media_type = ?,
                                jpg_size = ?,
                                raw_size = ?,
                                camera_status = ?,
                                last_slot_index = ?,
                                last_camera_id = ?,
                                last_seen_at = ?,
                                deleted_detected_at = NULL,
                                is_protected = ?
                            WHERE asset_hash = ?;
                        """, { stmt in
                            sqlite3_bind_int(stmt, 1, Int32(it.mediaType.rawValue))
                            sqlite3_bind_int64(stmt, 2, Int64(it.jpgSize))
                            sqlite3_bind_int64(stmt, 3, Int64(it.rawSize))
                            sqlite3_bind_int(stmt, 4, Int32(CameraPresenceStatus.presentOnCamera.rawValue))
                            sqlite3_bind_int(stmt, 5, Int32(it.slotIndex))
                            bindText(stmt, 6, cameraID)
                            sqlite3_bind_double(stmt, 7, now)
                            sqlite3_bind_int(stmt, 8, it.isProtected ? 1 : 0)
                            bindText(stmt, 9, prevHash)
                            if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                        }) { ok = false }
                        hashAliases[h] = prevHash
                        // Ensure missing-set calculation treats this migrated asset as still present
                        liveHashesBySlot[it.slotIndex, default: []].insert(prevHash)
                    } else {
                        if !withStmt("""
                            INSERT OR IGNORE INTO assets (
                                asset_hash, dir_name, stem, media_type, is_hsp,
                                jpg_size, raw_size, capture_wall_clock, has_gps, is_protected,
                                camera_status, last_slot_index, last_camera_id, last_seen_at
                            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                        """, { stmt in
                            bindText(stmt, 1, h)
                            bindText(stmt, 2, it.dirName)
                            bindText(stmt, 3, it.stem)
                            sqlite3_bind_int(stmt, 4, Int32(it.mediaType.rawValue))
                            sqlite3_bind_int(stmt, 5, it.isHSP ? 1 : 0)
                            sqlite3_bind_int64(stmt, 6, Int64(it.jpgSize))
                            sqlite3_bind_int64(stmt, 7, Int64(it.rawSize))
                            bindText(stmt, 8, it.captureWallClock)
                            sqlite3_bind_int(stmt, 9, it.knownHasGPS ? 1 : 0)
                            sqlite3_bind_int(stmt, 10, it.isProtected ? 1 : 0)
                            sqlite3_bind_int(stmt, 11, Int32(CameraPresenceStatus.presentOnCamera.rawValue))
                            sqlite3_bind_int(stmt, 12, Int32(it.slotIndex))
                            bindText(stmt, 13, cameraID)
                            sqlite3_bind_double(stmt, 14, now)
                            if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                        }) { ok = false }
                        addedHashes.append(h)
                    }
                }
            }

            // Classify missing previously-present items per scanned slot with Same-Card vs Different-Card guard
            let allLiveHashes = liveHashesBySlot.values.reduce(into: Set<String>()) { $0.formUnion($1) }
            for slot in scannedSlots {
                let prev = prevSlotPresent[slot] ?? []
                if prev.isEmpty { continue }
                let curSlot = liveHashesBySlot[slot] ?? []
                let missing = prev.subtracting(allLiveHashes)
                if missing.isEmpty { continue }

                let overlap = prev.intersection(curSlot).count
                let isDifferentCard = (prev.count >= 5 && overlap == 0)
                if isDifferentCard {
                    differentCardDetected = true
                    for h in missing {
                        if !withStmt("UPDATE assets SET camera_status = ? WHERE asset_hash = ?;", { stmt in
                            sqlite3_bind_int(stmt, 1, Int32(CameraPresenceStatus.offlineOtherCard.rawValue))
                            bindText(stmt, 2, h)
                            if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                        }) { ok = false }
                    }
                } else {
                    for h in missing {
                        if !withStmt("UPDATE assets SET camera_status = ?, deleted_detected_at = ? WHERE asset_hash = ?;", { stmt in
                            sqlite3_bind_int(stmt, 1, Int32(CameraPresenceStatus.deletedOnCamera.rawValue))
                            sqlite3_bind_double(stmt, 2, now)
                            bindText(stmt, 3, h)
                            if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                        }) { ok = false }
                        deletedHashes.append(h)
                    }
                }
            }

            // Find queued auto-copy items that are currently present on the connected camera
            var pendingAutoCopy: [String] = []
            if !withStmt("SELECT asset_hash FROM assets WHERE vault_copy_state = ? AND camera_status = ?;", { stmt in
                sqlite3_bind_int(stmt, 1, Int32(LocalCopyState.queued.rawValue))
                sqlite3_bind_int(stmt, 2, Int32(CameraPresenceStatus.presentOnCamera.rawValue))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    pendingAutoCopy.append(colText(stmt, 0))
                }
            }) { ok = false }

            exec(ok ? "COMMIT;" : "ROLLBACK;")
            return ReconciliationResult(
                addedHashes: ok ? addedHashes : [],
                deletedHashes: ok ? deletedHashes : [],
                differentCardDetected: ok ? differentCardDetected : false,
                pendingAutoCopyHashes: ok ? pendingAutoCopy : [],
                hashAliases: ok ? hashAliases : [:]
            )
        }
    }

    @discardableResult
    func deleteUnreferencedAsset(assetHash: String) -> Bool {
        queue.sync {
            let sql = """
                DELETE FROM assets
                WHERE asset_hash = ?
                  AND downloaded_to_photos = 0
                  AND vault_copy_state != ?
                  AND is_favorited = 0
                  AND NOT EXISTS (SELECT 1 FROM collection_items ci WHERE ci.asset_hash = assets.asset_hash);
            """
            var deleted = false
            withStmt(sql) { stmt in
                bindText(stmt, 1, assetHash)
                sqlite3_bind_int(stmt, 2, Int32(LocalCopyState.ready.rawValue))
                if sqlite3_step(stmt) == SQLITE_DONE {
                    deleted = sqlite3_changes(db) > 0
                }
            }
            return deleted
        }
    }

    func markDeletedOnCamera(
        assetHash: String,
        remainingMediaType: UInt8,
        newJpgSize: UInt64,
        newRawSize: UInt64
    ) {
        queue.sync {
            let now = Date().timeIntervalSince1970
            if remainingMediaType == 0 {
                withStmt("UPDATE assets SET camera_status = ?, deleted_detected_at = ? WHERE asset_hash = ?;") { stmt in
                    sqlite3_bind_int(stmt, 1, Int32(CameraPresenceStatus.deletedOnCamera.rawValue))
                    sqlite3_bind_double(stmt, 2, now)
                    bindText(stmt, 3, assetHash)
                    sqlite3_step(stmt)
                }
            } else {
                withStmt("UPDATE assets SET media_type = ?, jpg_size = ?, raw_size = ? WHERE asset_hash = ?;") { stmt in
                    sqlite3_bind_int(stmt, 1, Int32(remainingMediaType))
                    sqlite3_bind_int64(stmt, 2, Int64(newJpgSize))
                    sqlite3_bind_int64(stmt, 3, Int64(newRawSize))
                    bindText(stmt, 4, assetHash)
                    sqlite3_step(stmt)
                }
            }
        }
    }

    func markAllCameraStatusesOffline() {
        queue.sync {
            withStmt("UPDATE assets SET camera_status = ? WHERE camera_status = ?;") { stmt in
                sqlite3_bind_int(stmt, 1, Int32(CameraPresenceStatus.offline.rawValue))
                sqlite3_bind_int(stmt, 2, Int32(CameraPresenceStatus.presentOnCamera.rawValue))
                sqlite3_step(stmt)
            }
        }
    }

    // MARK: - SQLite Helpers

    private func loadCollectionCountsLocked() -> [String: Int] {
        var counts: [String: Int] = [:]
        withStmt("SELECT asset_hash, COUNT(*) FROM collection_items GROUP BY asset_hash;") { stmt in
            while sqlite3_step(stmt) == SQLITE_ROW {
                counts[colText(stmt, 0)] = Int(sqlite3_column_int(stmt, 1))
            }
        }
        return counts
    }

    private func maxManualRankLocked(collectionID: String) -> Double {
        var maxR: Double = 0
        withStmt("SELECT COALESCE(MAX(manual_rank), 0) FROM collection_items WHERE collection_id = ?;") { stmt in
            bindText(stmt, 1, collectionID)
            if sqlite3_step(stmt) == SQLITE_ROW {
                maxR = sqlite3_column_double(stmt, 0)
            }
        }
        return maxR
    }

    private func readAssetRow(_ stmt: OpaquePointer?, collectionCounts: [String: Int]) -> LibraryAsset {
        let h = colText(stmt, 0)
        let contentHash = colOptionalText(stmt, 1)
        let dir = colText(stmt, 2)
        let stem = colText(stmt, 3)
        let mType = CameraMediaType(rawValue: UInt8(sqlite3_column_int(stmt, 4))) ?? .jpeg
        let isHSP = sqlite3_column_int(stmt, 5) != 0
        let jpgSz = UInt64(max(0, sqlite3_column_int64(stmt, 6)))
        let rawSz = UInt64(max(0, sqlite3_column_int64(stmt, 7)))
        let wc = colText(stmt, 8)
        let hasGPS = sqlite3_column_int(stmt, 9) != 0
        let isProt = sqlite3_column_int(stmt, 10) != 0
        let hasThumb = sqlite3_column_int(stmt, 11) != 0
        let vaultState = LocalCopyState(rawValue: Int(sqlite3_column_int(stmt, 12))) ?? .none
        let vaultRel = colOptionalText(stmt, 13)
        let vaultKind = VaultMediaKind(rawValue: Int(sqlite3_column_int(stmt, 14))) ?? .none
        let dlPhotos = sqlite3_column_int(stmt, 15) != 0
        let phID = colOptionalText(stmt, 16)
        let dlAt = sqlite3_column_type(stmt, 17) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 17))
        let camStatus = CameraPresenceStatus(rawValue: Int(sqlite3_column_int(stmt, 18))) ?? .offline
        let lastSlot = Int(sqlite3_column_int(stmt, 19))
        let lastCam = colOptionalText(stmt, 20)
        let lastSeen = sqlite3_column_type(stmt, 21) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 21))
        let delAt = sqlite3_column_type(stmt, 22) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 22))
        let isFav = sqlite3_column_int(stmt, 23) != 0

        return LibraryAsset(
            assetHash: h,
            contentSHA256: contentHash,
            dirName: dir,
            stem: stem,
            mediaType: mType,
            isHSP: isHSP,
            jpgSize: jpgSz,
            rawSize: rawSz,
            captureWallClock: wc,
            captureDate: PhotoAssetHash.date(from: wc),
            hasGPS: hasGPS,
            isProtected: isProt,
            hasPersistentThumb: hasThumb,
            vaultCopyState: vaultState,
            vaultRelPath: vaultRel,
            vaultKind: vaultKind,
            downloadedToPhotos: dlPhotos,
            phAssetLocalID: phID,
            downloadedAt: dlAt,
            cameraStatus: camStatus,
            lastSlotIndex: lastSlot,
            lastCameraID: lastCam,
            lastSeenAt: lastSeen,
            deletedDetectedAt: delAt,
            isFavorited: isFav,
            collectionCount: collectionCounts[h] ?? 0
        )
    }

    @discardableResult
    private func exec(_ sql: String) -> Bool {
        guard let db else { return false }
        return sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    private func queryInt(_ sql: String) -> Int {
        var val = 0
        withStmt(sql) { stmt in
            if sqlite3_step(stmt) == SQLITE_ROW {
                val = Int(sqlite3_column_int(stmt, 0))
            }
        }
        return val
    }

    @discardableResult
    private func withStmt(_ sql: String, _ body: (OpaquePointer?) -> Void) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            return false
        }
        defer { sqlite3_finalize(stmt) }
        body(stmt)
        return true
    }

    private func bindText(_ stmt: OpaquePointer?, _ idx: Int32, _ text: String) {
        sqlite3_bind_text(stmt, idx, text, -1, transient)
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, _ idx: Int32, _ text: String?) {
        if let text {
            sqlite3_bind_text(stmt, idx, text, -1, transient)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func colText(_ stmt: OpaquePointer?, _ idx: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: ptr)
    }

    private func colOptionalText(_ stmt: OpaquePointer?, _ idx: Int32) -> String? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: ptr)
    }
}
