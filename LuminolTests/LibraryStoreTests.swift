import XCTest
import CoreImage
import SQLite3
@testable import Luminol

final class LibraryStoreTests: XCTestCase {
    private var tempDir: URL!
    private var db: LibraryDatabase!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LuminolLibTest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        db = LibraryDatabase(url: tempDir.appendingPathComponent("library.sqlite"))
    }

    override func tearDown() {
        db = nil
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func makeItem(
        objID: UInt32,
        slot: Int = 0,
        dir: String = "100_PANA",
        stem: String,
        mediaType: CameraMediaType = .jpeg,
        jpgSize: UInt32 = 8_000_000,
        rawSize: UInt32 = 0,
        wallClock: String = "20261227_100000",
        isProtected: Bool = false
    ) -> CameraPhotoItem {
        CameraPhotoItem(
            objID: objID,
            slotIndex: slot,
            mediaType: mediaType,
            stem: stem,
            dirName: dir,
            jpgSize: jpgSize,
            rawSize: rawSize,
            captureDate: PhotoAssetHash.date(from: wallClock),
            captureWallClock: wallClock,
            isHSP: false,
            knownHasGPS: false,
            isProtected: isProtected
        )
    }

    func testAssetHashIsTimezoneAndSlotIndependent() {
        let h1 = PhotoAssetHash.compute(
            dirName: "100_PANA", stem: "P1000123", mediaType: .rawJpeg,
            jpgSize: 8_123_456, rawSize: 38_000_000, captureWallClock: "20261227_143005"
        )
        let h2 = PhotoAssetHash.compute(
            dirName: "100_pana", stem: "p1000123", mediaType: .rawJpeg,
            jpgSize: 8_123_456, rawSize: 38_000_000, captureWallClock: "20261227_143005"
        )
        XCTAssertEqual(h1, h2)
        XCTAssertEqual(h1.count, 32)

        // Same photo in SD1 vs SD2 with shifted objID produces identical assetHash
        let sd1 = makeItem(objID: 1, slot: 0, stem: "P1000123", jpgSize: 8_123_456, wallClock: "20261227_143005")
        let sd2 = makeItem(objID: 100099, slot: 1, stem: "P1000123", jpgSize: 8_123_456, wallClock: "20261227_143005")
        XCTAssertEqual(sd1.assetHash, sd2.assetHash)

        // Different file size yields distinct hash
        let other = makeItem(objID: 2, slot: 0, stem: "P1000123", jpgSize: 8_123_457, wallClock: "20261227_143005")
        XCTAssertNotEqual(sd1.assetHash, other.assetHash)
    }

    func testDeterministicTotalOrderSortingWithIdenticalTimestamps() {
        let a = makeItem(objID: 1, dir: "100_PANA", stem: "P1000001", wallClock: "20261227_100000")
        let b = makeItem(objID: 2, dir: "100_PANA", stem: "P1000002", wallClock: "20261227_100000")
        let c = makeItem(objID: 3, dir: "101_PANA", stem: "P1000001", wallClock: "20261227_100000")
        let d = makeItem(objID: 4, dir: "100_PANA", stem: "P1000001", wallClock: "20261227_100001")

        _ = db.reconcileCatalog(liveItems: [a, b, c, d], scannedSlots: [0])
        let sorted = db.loadAllAssets()
        XCTAssertEqual(sorted.map { "\($0.dirName)/\($0.stem)/\($0.captureWallClock)" }, [
            "100_PANA/P1000001/20261227_100001",
            "101_PANA/P1000001/20261227_100000",
            "100_PANA/P1000002/20261227_100000",
            "100_PANA/P1000001/20261227_100000"
        ])
    }

    func testCollectionsFavoritesAndSortModesPersistAcrossReopen() {
        let items = [
            makeItem(objID: 1, stem: "P1000001", wallClock: "20261227_100001"),
            makeItem(objID: 2, stem: "P1000002", wallClock: "20261227_100002"),
            makeItem(objID: 3, stem: "P1000003", wallClock: "20261227_100003")
        ]
        _ = db.reconcileCatalog(liveItems: items, scannedSlots: [0])

        XCTAssertTrue(db.toggleFavorite(assetHash: items[0].assetHash))
        let col = db.createCollection(title: "Japan Trip")
        db.addAssets([items[0].assetHash, items[2].assetHash], toCollection: col.id)
        db.updateCollectionSort(id: col.id, mode: .captureAsc)

        // Reopen DB from disk and verify persistence
        let db2 = LibraryDatabase(url: tempDir.appendingPathComponent("library.sqlite"))
        let cols = db2.loadCollections()
        XCTAssertEqual(cols.count, 2)
        let reopenedCol = cols.first(where: { $0.id == col.id })
        XCTAssertEqual(reopenedCol?.title, "Japan Trip")
        XCTAssertEqual(reopenedCol?.itemCount, 2)
        XCTAssertEqual(reopenedCol?.sortMode, .captureAsc)
        XCTAssertEqual(
            db2.loadCollectionAssetHashes(collectionID: col.id, sortMode: .captureAsc),
            [items[0].assetHash, items[2].assetHash]
        )
        XCTAssertEqual(db2.asset(for: items[0].assetHash)?.isFavorited, true)
    }

    func testReconciliationSameCardDeletionAndOtherCardGuard() {
        let cardA = (1...6).map { i in
            makeItem(objID: UInt32(i), stem: String(format: "P100000%d", i), wallClock: "20261227_10000\(i)")
        }
        let r1 = db.reconcileCatalog(liveItems: cardA, scannedSlots: [0])
        XCTAssertEqual(r1.addedHashes.count, 6)
        XCTAssertFalse(r1.differentCardDetected)

        // Mark #1 as downloaded & favorited
        db.markDownloadedToPhotos(assetHash: cardA[0].assetHash, phAssetLocalID: "ph-1")
        _ = db.toggleFavorite(assetHash: cardA[0].assetHash)

        // Same card, #1 deleted on camera + #7 newly shot
        let cardAAfter = Array(cardA.dropFirst()) + [
            makeItem(objID: 7, stem: "P1000007", wallClock: "20261227_100007")
        ]
        let r2 = db.reconcileCatalog(liveItems: cardAAfter, scannedSlots: [0])
        XCTAssertFalse(r2.differentCardDetected)
        XCTAssertEqual(r2.addedHashes.count, 1)
        XCTAssertEqual(r2.deletedHashes, [cardA[0].assetHash])

        // Local downloaded copy & favorite MUST remain intact!
        let deletedAsset = db.asset(for: cardA[0].assetHash)
        XCTAssertEqual(deletedAsset?.cameraStatus, .deletedOnCamera)
        XCTAssertEqual(deletedAsset?.downloadedToPhotos, true)
        XCTAssertEqual(deletedAsset?.isFavorited, true)

        // Swap to completely different SD card (0 overlap, >= 5 previous items)
        let cardB = (1...5).map { i in
            makeItem(objID: UInt32(i), stem: String(format: "P200000%d", i), wallClock: "20261228_12000\(i)")
        }
        let r3 = db.reconcileCatalog(liveItems: cardB, scannedSlots: [0])
        XCTAssertTrue(r3.differentCardDetected)
        XCTAssertTrue(r3.deletedHashes.isEmpty)
        XCTAssertEqual(db.asset(for: cardA[1].assetHash)?.cameraStatus, .offlineOtherCard)
    }

    func testMarkDownloadedAndDeleteCollectionClearOrphanedQueuedState() {
        let a = makeItem(objID: 1, stem: "P1000701", wallClock: "20261227_130001")
        let b = makeItem(objID: 2, stem: "P1000702", wallClock: "20261227_130002")
        let c = makeItem(objID: 3, stem: "P1000703", wallClock: "20261227_130003")
        _ = db.reconcileCatalog(liveItems: [a, b, c], scannedSlots: [0])

        let col = db.createCollection(title: "Temp")
        db.addAssets([a.assetHash, b.assetHash], toCollection: col.id)
        db.updateVaultCopyState(assetHash: a.assetHash, state: .queued)
        db.updateVaultCopyState(assetHash: b.assetHash, state: .queued)
        db.updateVaultCopyState(assetHash: c.assetHash, state: .downloading)

        // P0-1: Downloading to Apple Photos clears `.queued`
        db.markDownloadedToPhotos(assetHash: a.assetHash, phAssetLocalID: "ph-a")
        XCTAssertEqual(db.asset(for: a.assetHash)?.vaultCopyState, LocalCopyState.none)

        // P0-1: Deleting collection clears `.queued` for now-unreferenced asset b
        db.deleteCollection(id: col.id)
        XCTAssertEqual(db.asset(for: b.assetHash)?.vaultCopyState, LocalCopyState.none)

        // P1-6: Reopening DB resets stale `.downloading` -> `.queued`
        let db2 = LibraryDatabase(url: tempDir.appendingPathComponent("library.sqlite"))
        XCTAssertEqual(db2.asset(for: c.assetHash)?.vaultCopyState, .queued)
    }

    func testMigratesV1ManualRankNotNullAndKeepsFavoritesWorking() {
        let v1URL = tempDir.appendingPathComponent("legacy_v1.sqlite")
        var rawDB: OpaquePointer? = nil
        XCTAssertEqual(sqlite3_open(v1URL.path, &rawDB), SQLITE_OK)
        let ddl = """
            CREATE TABLE assets (
                asset_hash TEXT PRIMARY KEY,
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
                camera_status INTEGER NOT NULL DEFAULT 0,
                last_slot_index INTEGER NOT NULL DEFAULT 0,
                is_favorited INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE collections (
                id TEXT PRIMARY KEY,
                kind INTEGER NOT NULL,
                title TEXT NOT NULL,
                cover_asset_hash TEXT,
                sort_mode INTEGER NOT NULL DEFAULT 0,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
            );
            CREATE TABLE collection_items (
                collection_id TEXT NOT NULL,
                asset_hash TEXT NOT NULL,
                manual_rank REAL NOT NULL,
                added_at REAL NOT NULL,
                PRIMARY KEY (collection_id, asset_hash)
            );
            PRAGMA user_version = 1;
        """
        XCTAssertEqual(sqlite3_exec(rawDB, ddl, nil, nil, nil), SQLITE_OK)
        sqlite3_close(rawDB)

        let migrated = LibraryDatabase(url: v1URL)
        let item = makeItem(objID: 1, stem: "P1000999", wallClock: "20261227_150000")
        _ = migrated.reconcileCatalog(liveItems: [item], scannedSlots: [0])
        XCTAssertTrue(migrated.toggleFavorite(assetHash: item.assetHash))
        XCTAssertTrue(migrated.loadCollectionAssetHashes(collectionID: PhotoCollection.favoritesID, sortMode: .captureDesc).contains(item.assetHash))
        XCTAssertFalse(migrated.toggleFavorite(assetHash: item.assetHash))
        XCTAssertFalse(migrated.loadCollectionAssetHashes(collectionID: PhotoCollection.favoritesID, sortMode: .captureDesc).contains(item.assetHash))

        let col = migrated.createCollection(title: "Migrated")
        migrated.addAssets([item.assetHash], toCollection: col.id)
        XCTAssertEqual(migrated.loadCollectionAssetHashes(collectionID: col.id, sortMode: .captureDesc), [item.assetHash])
    }

    func testReconcileMigratesPrimaryKeyWhenSidecarRemoved() {
        let rawJpg = makeItem(
            objID: 10,
            stem: "P1001234",
            mediaType: .rawJpeg,
            jpgSize: 4_000_000,
            rawSize: 28_000_000,
            wallClock: "20261227_160000"
        )
        _ = db.reconcileCatalog(liveItems: [rawJpg], scannedSlots: [0])
        XCTAssertTrue(db.toggleFavorite(assetHash: rawJpg.assetHash))
        let col = db.createCollection(title: "Keep")
        db.addAssets([rawJpg.assetHash], toCollection: col.id)
        db.markDownloadedToPhotos(assetHash: rawJpg.assetHash, phAssetLocalID: "ph-1234")

        let jpgOnly = makeItem(
            objID: 10,
            stem: "P1001234",
            mediaType: .jpeg,
            jpgSize: 4_000_000,
            rawSize: 0,
            wallClock: "20261227_160000"
        )
        XCTAssertNotEqual(rawJpg.assetHash, jpgOnly.assetHash)
        let r = db.reconcileCatalog(liveItems: [jpgOnly], scannedSlots: [0])
        XCTAssertTrue(r.addedHashes.isEmpty)
        XCTAssertTrue(r.deletedHashes.isEmpty)
        XCTAssertNil(db.asset(for: rawJpg.assetHash))
        let migrated = db.asset(for: jpgOnly.assetHash)
        XCTAssertNotNil(migrated)
        XCTAssertEqual(migrated?.isFavorited, true)
        XCTAssertEqual(migrated?.downloadedToPhotos, true)
        XCTAssertEqual(migrated?.rawSize, 0)
        XCTAssertEqual(db.loadCollectionAssetHashes(collectionID: col.id, sortMode: .captureDesc), [jpgOnly.assetHash])
        XCTAssertEqual(db.loadCollectionAssetHashes(collectionID: PhotoCollection.favoritesID, sortMode: .captureDesc), [jpgOnly.assetHash])
    }

    func testThumbClearAndOrphanPruneProtectLocalAndCollectedAssets() {
        let camOnly = makeItem(objID: 1, stem: "P1000801", wallClock: "20261227_140001")
        let downloaded = makeItem(objID: 2, stem: "P1000802", wallClock: "20261227_140002")
        let favorited = makeItem(objID: 3, stem: "P1000803", wallClock: "20261227_140003")
        let inCol = makeItem(objID: 4, stem: "P1000804", wallClock: "20261227_140004")
        let deletedOrphan = makeItem(objID: 5, stem: "P1000805", wallClock: "20261227_140005")
        let items = [camOnly, downloaded, favorited, inCol, deletedOrphan]
        _ = db.reconcileCatalog(liveItems: items, scannedSlots: [0])
        for it in items {
            db.markPersistentThumb(assetHash: it.assetHash, hasThumb: true)
        }
        db.markDownloadedToPhotos(assetHash: downloaded.assetHash, phAssetLocalID: "ph-dl")
        _ = db.toggleFavorite(assetHash: favorited.assetHash)
        let col = db.createCollection(title: "Keep")
        db.addAssets([inCol.assetHash], toCollection: col.id)
        db.markDeletedOnCamera(assetHash: deletedOrphan.assetHash, remainingMediaType: 0, newJpgSize: 0, newRawSize: 0)
        db.markDeletedOnCamera(assetHash: downloaded.assetHash, remainingMediaType: 0, newJpgSize: 0, newRawSize: 0)

        XCTAssertEqual(db.countOrphanedDeletedThumbs(), 1)
        let cleared = db.clearAllCameraOnlyThumbFlags()
        XCTAssertEqual(Set(cleared), Set([camOnly.assetHash, deletedOrphan.assetHash]))
        XCTAssertEqual(db.asset(for: downloaded.assetHash)?.hasPersistentThumb, true)
        XCTAssertEqual(db.asset(for: favorited.assetHash)?.hasPersistentThumb, true)
        XCTAssertEqual(db.asset(for: inCol.assetHash)?.hasPersistentThumb, true)

        let pruned = db.pruneOrphanedDeletedAssets()
        XCTAssertEqual(pruned, [deletedOrphan.assetHash])
        XCTAssertNil(db.asset(for: deletedOrphan.assetHash))
        XCTAssertNotNil(db.asset(for: downloaded.assetHash))
    }

    func testGridScrubSelectionEdgeCases() {
        var state = GridScrubSelectionState()
        let emptySel = state.begin(at: 0, orderedHashes: [], currentSelection: ["keep"])
        XCTAssertFalse(state.isActive)
        XCTAssertEqual(emptySel, ["keep"])

        let hashes = ["a", "b", "c"]
        let oobSel = state.begin(at: 99, orderedHashes: hashes, currentSelection: ["a"])
        XCTAssertFalse(state.isActive)
        XCTAssertEqual(oobSel, ["a"])

        let started = state.begin(at: 1, orderedHashes: hashes, currentSelection: [])
        XCTAssertEqual(started, ["b"])
        let badUpdate = state.update(to: -1, orderedHashes: hashes)
        XCTAssertEqual(badUpdate, [])
        state.end()
    }

    func testDeleteWireParity44Bytes() {
        let item = makeItem(
            objID: 100005, slot: 1, dir: "102_PANA", stem: "P1000777",
            mediaType: .rawJpeg, jpgSize: 9_123_456, rawSize: 38_654_321
        )
        let payload = GalleryProtocol.encodeDeletePayload(item: item, mask: .all)
        XCTAssertEqual(payload.count, 44)
        XCTAssertEqual(GalleryProtocol.readU32LE(payload, at: 0), 100005)
        XCTAssertEqual(payload[4], 1)
        XCTAssertEqual(payload[5], GalleryProtocol.DeleteMask.all.rawValue)
        XCTAssertEqual(payload[6], CameraMediaType.rawJpeg.rawValue)
        XCTAssertEqual(GalleryProtocol.readU32LE(payload, at: 8), 9_123_456)
        XCTAssertEqual(GalleryProtocol.readU32LE(payload, at: 12), 38_654_321)
        XCTAssertEqual(GalleryProtocol.readCString(payload, at: 16, maxLen: 8), "102_PANA")
        XCTAssertEqual(GalleryProtocol.readCString(payload, at: 24, maxLen: 16), "P1000777")

        var rsp = Data(repeating: 0, count: 8)
        rsp[0] = 0 // OK
        rsp[1] = 1 // deleted JPG
        rsp[2] = CameraMediaType.raw.rawValue
        rsp[4] = 0xA5; rsp[5] = 0x86; rsp[6] = 0x01; rsp[7] = 0x00 // 100005 LE
        let decoded = GalleryProtocol.decodeDeleteResponse(rsp)
        XCTAssertEqual(decoded?.status, 0)
        XCTAssertEqual(decoded?.deletedMask, .jpg)
        XCTAssertEqual(decoded?.remainingMediaType, CameraMediaType.raw.rawValue)
        XCTAssertEqual(decoded?.objID, 100005)
    }

    func testHDImageEncodingProduces1620x1080HEIC() throws {
        let size = CGSize(width: 3000, height: 2000)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let img = renderer.image { ctx in
            UIColor.systemIndigo.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            UIColor.systemOrange.setFill()
            ctx.fill(CGRect(x: 400, y: 300, width: 900, height: 600))
        }
        let jpegData = try XCTUnwrap(img.jpegData(compressionQuality: 0.85))
        let encoded = try XCTUnwrap(GalleryImageCache.encodeHDImage(from: jpegData))

        let cg = try XCTUnwrap(encoded.decodedImage.cgImage)
        XCTAssertEqual(cg.width, 1620)
        XCTAssertEqual(cg.height, 1080)
        XCTAssertGreaterThan(encoded.data.count, 0)

        let roundTrip = try XCTUnwrap(GalleryImageCache.decodeImage(from: encoded.data, maxPixel: 1620))
        let rtCG = try XCTUnwrap(roundTrip.cgImage)
        XCTAssertEqual(rtCG.width, 1620)
        XCTAssertEqual(rtCG.height, 1080)

        let boxType = String(decoding: encoded.data[4..<8], as: UTF8.self)
        XCTAssertEqual(boxType, "ftyp")
        let headerPrefix = String(decoding: encoded.data[8..<min(encoded.data.count, 32)], as: UTF8.self)
        XCTAssertTrue(headerPrefix.contains("heic") || headerPrefix.contains("mif1"))
    }

    func testLocalMediaVaultTwoTierHDThumbnailReplacement() throws {
        let vaultDir = tempDir.appendingPathComponent("vault", isDirectory: true)
        let vault = LocalMediaVault(rootURL: vaultDir)
        let hash = "0123456789abcdef0123456789abcdef"

        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        let lowImg = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 120), format: fmt).image { ctx in
            UIColor.gray.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 120))
        }
        let lowData = try XCTUnwrap(lowImg.jpegData(compressionQuality: 0.7))

        vault.storePersistentThumb(data: lowData, for: hash, sync: true)
        XCTAssertTrue(vault.hasPersistentThumb(for: hash))
        XCTAssertFalse(vault.hasPersistentHDThumb(for: hash))
        XCTAssertNil(vault.loadPersistentHDThumb(for: hash))
        XCTAssertNotNil(vault.loadPersistentThumb(for: hash, maxPixel: 360))
        XCTAssertTrue(FileManager.default.fileExists(atPath: vault.persistentThumbURL(for: hash).path))

        let hiImg = UIGraphicsImageRenderer(size: CGSize(width: 1620, height: 1080), format: fmt).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 1620, height: 1080))
        }
        let hiJPEG = try XCTUnwrap(hiImg.jpegData(compressionQuality: 0.85))
        let hiEncoded = try XCTUnwrap(GalleryImageCache.encodeHDImage(from: hiJPEG))

        vault.storePersistentHDThumb(data: hiEncoded.data, for: hash, sync: true)
        XCTAssertTrue(vault.hasPersistentThumb(for: hash))
        XCTAssertTrue(vault.hasPersistentHDThumb(for: hash))
        XCTAssertFalse(FileManager.default.fileExists(atPath: vault.persistentThumbURL(for: hash).path))

        let gridThumb = try XCTUnwrap(vault.loadPersistentThumb(for: hash, maxPixel: 360))
        XCTAssertLessThanOrEqual(max(gridThumb.cgImage!.width, gridThumb.cgImage!.height), 360)
        let hdThumb = try XCTUnwrap(vault.loadPersistentHDThumb(for: hash, maxPixel: 1620))
        XCTAssertEqual(hdThumb.cgImage?.width, 1620)
        XCTAssertEqual(hdThumb.cgImage?.height, 1080)

        // Low-res write must NOT downgrade or recreate .jpg once HD exists
        vault.storePersistentThumb(data: lowData, for: hash, sync: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: vault.persistentThumbURL(for: hash).path))
        XCTAssertTrue(vault.hasPersistentHDThumb(for: hash))

        // Path traversal guard: vaultOriginalExists maps to originals/foo.jpg which does not exist.
        XCTAssertFalse(vault.vaultOriginalExists(relPath: "../thumbs/foo.jpg"))

        // Cleanup removes all tiers
        vault.deletePersistentThumb(for: hash, sync: true)
        XCTAssertFalse(vault.hasPersistentThumb(for: hash))
        XCTAssertFalse(vault.hasPersistentHDThumb(for: hash))
        XCTAssertNil(vault.persistentHDThumbURL(for: hash))
    }

    func testPollStatusWireParity() {
        var rsp = Data(repeating: 0, count: 16)
        rsp[0] = 0x07; rsp[1] = 0x00; rsp[2] = 0x00; rsp[3] = 0x00 // changeSeq = 7
        rsp[4] = 0x2A; rsp[5] = 0x00; rsp[6] = 0x00; rsp[7] = 0x00 // sd1 = 42
        rsp[8] = 0x05; rsp[9] = 0x00; rsp[10] = 0x00; rsp[11] = 0x00 // sd2 = 5
        rsp[12] = 0x05; // shotSettling | busy
        let decoded = GalleryProtocol.decodeStatusResponse(rsp)
        XCTAssertEqual(decoded?.changeSeq, 7)
        XCTAssertEqual(decoded?.sd1Count, 42)
        XCTAssertEqual(decoded?.sd2Count, 5)
        XCTAssertEqual(decoded?.isShotSettling, true)
        XCTAssertEqual(decoded?.isScanActive, false)
        XCTAssertEqual(decoded?.isBusy, true)
    }

    func testGridScrubSelectionRangeAndDeselect() {
        let hashes = (0..<8).map { "h\($0)" }
        var state = GridScrubSelectionState()

        // Start with h0 already selected; scrub forward h2 -> h5
        var sel: Set<String> = ["h0"]
        sel = state.begin(at: 2, orderedHashes: hashes, currentSelection: sel)
        XCTAssertEqual(state.mode, .selecting)
        XCTAssertEqual(sel, ["h0", "h2"])

        sel = state.update(to: 5, orderedHashes: hashes)
        XCTAssertEqual(sel, ["h0", "h2", "h3", "h4", "h5"])

        // Reverse drag back to h3 -> h4, h5 cleanly unselected while h0 stays untouched!
        sel = state.update(to: 3, orderedHashes: hashes)
        XCTAssertEqual(sel, ["h0", "h2", "h3"])
        state.end()

        // Start on already-selected h3 -> enters deselecting mode; drag h3 -> h2 unselects both
        sel = state.begin(at: 3, orderedHashes: hashes, currentSelection: sel)
        XCTAssertEqual(state.mode, .deselecting)
        XCTAssertEqual(sel, ["h0", "h2"])

        sel = state.update(to: 2, orderedHashes: hashes)
        XCTAssertEqual(sel, ["h0"])
        state.end()
    }

    func testInMemoryDataLRUEvictionRecencyAndLimits() {
        let lru = InMemoryDataLRU(maxBytes: 10)
        let d4a = Data(repeating: 0x01, count: 4)
        let d4b = Data(repeating: 0x02, count: 4)
        let d4c = Data(repeating: 0x03, count: 4)
        let d3 = Data(repeating: 0x04, count: 3)

        // Empty and oversize entries are rejected without evicting existing data
        XCTAssertFalse(lru.insert(Data(), for: "empty"))
        XCTAssertTrue(lru.insert(d4a, for: "a"))
        XCTAssertTrue(lru.insert(d4b, for: "b"))
        XCTAssertEqual(lru.totalBytes, 8)
        XCTAssertEqual(lru.count, 2)
        XCTAssertFalse(lru.insert(Data(repeating: 0xFF, count: 11), for: "too-big"))
        XCTAssertEqual(lru.totalBytes, 8)
        XCTAssertTrue(lru.contains("a"))
        XCTAssertTrue(lru.contains("b"))

        // contains() does NOT alter recency; data(for:) promotes "a" -> MRU so "b" is evicted next
        XCTAssertEqual(lru.data(for: "a"), d4a)
        XCTAssertTrue(lru.insert(d4c, for: "c"))
        XCTAssertEqual(lru.totalBytes, 8)
        XCTAssertTrue(lru.contains("a"))
        XCTAssertFalse(lru.contains("b"))
        XCTAssertTrue(lru.contains("c"))

        // touch() promotes "a" -> MRU so "c" is evicted when inserting "d"
        lru.touch("a")
        XCTAssertTrue(lru.insert(d3, for: "d")) // 4+4+3=11 > 10 -> evicts "c"
        XCTAssertEqual(lru.totalBytes, 7)
        XCTAssertTrue(lru.contains("a"))
        XCTAssertFalse(lru.contains("c"))
        XCTAssertTrue(lru.contains("d"))

        // Overwriting an existing key updates byte count accurately
        let d6 = Data(repeating: 0x05, count: 6)
        XCTAssertTrue(lru.insert(d6, for: "a")) // 6+3=9 <= 10
        XCTAssertEqual(lru.totalBytes, 9)
        XCTAssertEqual(lru.data(for: "a"), d6)

        // remove() and removeAll() reset accounting cleanly
        lru.remove(for: "d")
        XCTAssertEqual(lru.totalBytes, 6)
        XCTAssertEqual(lru.count, 1)
        lru.removeAll()
        XCTAssertEqual(lru.totalBytes, 0)
        XCTAssertEqual(lru.count, 0)
    }

    func testGalleryImageCacheInMemoryJPEGPersistsAfterHEICEncodingAndNeverWritesToDisk() throws {
        let testKey = "unit_test_lru_\(UUID().uuidString)"
        let cache = GalleryImageCache(rootURL: tempDir.appendingPathComponent("cache_lru", isDirectory: true))

        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        let img = UIGraphicsImageRenderer(size: CGSize(width: 2400, height: 1600), format: fmt).image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 2400, height: 1600))
        }
        let jpegData = try XCTUnwrap(img.jpegData(compressionQuality: 0.85))
        let beforeBytes = cache.inMemoryJPEGBytes

        XCTAssertTrue(cache.storeInMemoryJPEG(jpegData, for: testKey))
        XCTAssertEqual(cache.inMemoryJPEGBytes, beforeBytes + jpegData.count)
        XCTAssertNil(cache.previewDataURL(for: testKey))

        // Encode 1620×1080 HEIC and persist to a temp vault — RAM JPG must remain intact and untouched on cache disk
        let vaultDir = tempDir.appendingPathComponent("vault_lru", isDirectory: true)
        let vault = LocalMediaVault(rootURL: vaultDir)
        let encoded = try XCTUnwrap(GalleryImageCache.encodeHDImage(from: jpegData))
        vault.storePersistentHDThumb(data: encoded.data, for: testKey, sync: true)
        cache.flushIOForTesting()

        XCTAssertEqual(cache.inMemoryJPEG(for: testKey), jpegData)
        XCTAssertNil(cache.previewDataURL(for: testKey))

        // Also ensure GalleryImageCache.maxInMemoryJPEGBytes is exactly 100 MiB
        XCTAssertEqual(GalleryImageCache.maxInMemoryJPEGBytes, 100 * 1024 * 1024)
    }

    func testDeleteUnreferencedAssetAndLocalPreviewCleanup() throws {
        let plain = makeItem(objID: 1, stem: "P1000901", wallClock: "20261227_160001")
        let downloaded = makeItem(objID: 2, stem: "P1000902", wallClock: "20261227_160002")
        let vaulted = makeItem(objID: 3, stem: "P1000903", wallClock: "20261227_160003")
        let fav = makeItem(objID: 4, stem: "P1000904", wallClock: "20261227_160004")
        let inCol = makeItem(objID: 5, stem: "P1000905", wallClock: "20261227_160005")
        _ = db.reconcileCatalog(liveItems: [plain, downloaded, vaulted, fav, inCol], scannedSlots: [0])

        db.markDownloadedToPhotos(assetHash: downloaded.assetHash, phAssetLocalID: "ph-keep")
        db.updateVaultCopyState(assetHash: vaulted.assetHash, state: .ready, relPath: "originals/keep.JPG", kind: .jpg)
        _ = db.toggleFavorite(assetHash: fav.assetHash)
        let col = db.createCollection(title: "Saved")
        db.addAssets([inCol.assetHash], toCollection: col.id)

        XCTAssertTrue(db.deleteUnreferencedAsset(assetHash: plain.assetHash))
        XCTAssertNil(db.asset(for: plain.assetHash))
        XCTAssertFalse(db.deleteUnreferencedAsset(assetHash: downloaded.assetHash))
        XCTAssertFalse(db.deleteUnreferencedAsset(assetHash: vaulted.assetHash))
        XCTAssertFalse(db.deleteUnreferencedAsset(assetHash: fav.assetHash))
        XCTAssertFalse(db.deleteUnreferencedAsset(assetHash: inCol.assetHash))
        XCTAssertNotNil(db.asset(for: downloaded.assetHash))
        XCTAssertNotNil(db.asset(for: vaulted.assetHash))
        XCTAssertNotNil(db.asset(for: fav.assetHash))
        XCTAssertNotNil(db.asset(for: inCol.assetHash))

        // Verify local preview/thumb/LRU cleanup removes every tier for an un-downloaded photo
        let key = "unit_test_del_preview_\(UUID().uuidString)"
        let cache = GalleryImageCache(rootURL: tempDir.appendingPathComponent("cache_del", isDirectory: true))
        let vaultDir = tempDir.appendingPathComponent("vault_del", isDirectory: true)
        let vault = LocalMediaVault(rootURL: vaultDir)

        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        let img = UIGraphicsImageRenderer(size: CGSize(width: 640, height: 480), format: fmt).image { ctx in
            UIColor.systemGreen.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
        }
        let jpgData = try XCTUnwrap(img.jpegData(compressionQuality: 0.8))
        let encoded = try XCTUnwrap(GalleryImageCache.encodeHDImage(from: jpgData))

        cache.storeInMemoryJPEG(jpgData, for: key)
        cache.cacheDecodedThumbnail(img, for: key)
        cache.storePreviewEncoded(encoded.data, decodedImage: img, for: key)
        cache.flushIOForTesting()
        vault.storePersistentThumb(data: jpgData, for: key, sync: true)
        vault.storePersistentHDThumb(data: encoded.data, for: key, sync: true)

        cache.removePreview(for: key)
        cache.removeThumbnail(for: key)
        cache.flushIOForTesting()
        vault.deletePersistentThumb(for: key, sync: true)

        XCTAssertNil(cache.inMemoryJPEG(for: key))
        XCTAssertNil(cache.memoryThumbnail(for: key))
        XCTAssertNil(cache.memoryPreview(for: key))
        XCTAssertFalse(vault.hasPersistentThumb(for: key))
        XCTAssertFalse(vault.hasPersistentHDThumb(for: key))
    }

    @MainActor
    func testIsCacheableFullJPEGValidatesKindAndSize() {
        let item = makeItem(objID: 10, stem: "P1000910", wallClock: "20261227_170001")
        _ = db.reconcileCatalog(liveItems: [item], scannedSlots: [0])
        let asset = db.asset(for: item.assetHash)!
        var fullData = Data([0xFF, 0xD8, 0xFF, 0xE0])
        fullData.append(Data(repeating: 0xAA, count: Int(asset.jpgSize) - 4))
        XCTAssertTrue(GalleryStore.isCacheableFullJPEG(data: fullData, asset: asset, deliveredKind: .fullJPG, expectedSize: fullData.count))
        XCTAssertTrue(GalleryStore.isCacheableFullJPEG(data: fullData, asset: asset, deliveredKind: .preview, expectedSize: fullData.count))
        XCTAssertFalse(GalleryStore.isCacheableFullJPEG(data: fullData, asset: asset, deliveredKind: .thumb, expectedSize: fullData.count))
        // Downscaled preview smaller than asset.jpgSize must NOT be cached as full JPG.
        var smallPreview = Data([0xFF, 0xD8, 0xFF, 0xE0])
        smallPreview.append(Data(repeating: 0xBB, count: 2048))
        XCTAssertFalse(GalleryStore.isCacheableFullJPEG(data: smallPreview, asset: asset, deliveredKind: .preview, expectedSize: smallPreview.count))
    }

    func testCameraAPSubnetDetection() {
        func ipv4NBO(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> UInt32 {
            var v: UInt32 = 0
            withUnsafeMutableBytes(of: &v) { raw in
                raw[0] = a; raw[1] = b; raw[2] = c; raw[3] = d
            }
            return v
        }

        XCTAssertFalse(GalleryClient.isAnyIPv4InCameraAPSubnet([]))
        XCTAssertFalse(GalleryClient.isAnyIPv4InCameraAPSubnet([ipv4NBO(192, 168, 1, 42)]))
        XCTAssertFalse(GalleryClient.isAnyIPv4InCameraAPSubnet([ipv4NBO(192, 168, 55, 2)]))
        XCTAssertFalse(GalleryClient.isAnyIPv4InCameraAPSubnet([ipv4NBO(10, 0, 54, 2)]))
        XCTAssertTrue(GalleryClient.isAnyIPv4InCameraAPSubnet([ipv4NBO(192, 168, 54, 2)]))
        XCTAssertTrue(GalleryClient.isAnyIPv4InCameraAPSubnet([ipv4NBO(192, 168, 1, 42), ipv4NBO(192, 168, 54, 15)]))
    }

    func testHDRGainMapHEICEncodeAndDecodeRoundTrip() throws {
        let width = 640
        let height = 480
        let cs = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGBitmapInfo.byteOrder16Little.rawValue
                | CGBitmapInfo.floatComponents.rawValue
                | CGImageAlphaInfo.noneSkipLast.rawValue
        )
        var pixels = [UInt16](repeating: 0, count: width * height * 4)
        let midVal = Float16(0.5).bitPattern
        let hdrVal = Float16(2.5).bitPattern // > 1.0 SDR white => true HDR specular highlight
        let oneVal = Float16(1.0).bitPattern
        for y in 0..<height {
            for x in 0..<width {
                let off = (y * width + x) * 4
                let v = (x >= width / 2 && y < height / 2) ? hdrVal : midVal
                pixels[off + 0] = v
                pixels[off + 1] = v
                pixels[off + 2] = v
                pixels[off + 3] = oneVal
            }
        }
        let data = Data(bytes: &pixels, count: pixels.count * MemoryLayout<UInt16>.size)
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        let hdrCG = try XCTUnwrap(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 16,
            bitsPerPixel: 64,
            bytesPerRow: width * 8,
            space: cs,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))

        // Encode as ISO 21496-1 Gain Map JPEG via CoreImage (matching hdrgm.s5p output format)
        let ciCtx = CIContext(options: [.cacheIntermediates: false])
        let hdrCI = CIImage(cgImage: hdrCG, options: [.contentHeadroom: 2.5])
        let sdrCS = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        var sdrPixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let off = (y * width + x) * 4
                let v: UInt8 = (x >= width / 2 && y < height / 2) ? 255 : 186
                sdrPixels[off + 0] = v
                sdrPixels[off + 1] = v
                sdrPixels[off + 2] = v
                sdrPixels[off + 3] = 255
            }
        }
        let sdrProvider = try XCTUnwrap(CGDataProvider(data: Data(sdrPixels) as CFData))
        let sdrCG = try XCTUnwrap(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: sdrCS,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: sdrProvider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let hdrJPEG = try XCTUnwrap(ciCtx.jpegRepresentation(
            of: CIImage(cgImage: sdrCG),
            colorSpace: sdrCS,
            options: [.hdrImage: hdrCI]
        ))
        // iOS 18.2 Simulator runtime (22C150) does not synthesize ISO/Apple Gain Maps via
        // CIContext(.hdrImage); verify fallback encoding works everywhere and skip only the
        // gain-map round-trip assertions when the simulator runtime lacks synthesis support.
        guard GalleryImageCache.hasHDRGainMap(in: hdrJPEG) else {
            let fallback = try XCTUnwrap(GalleryImageCache.encodeHDImage(from: hdrJPEG, maxPixel: 1620))
            XCTAssertFalse(fallback.data.isEmpty)
            let thumbImg = try XCTUnwrap(GalleryImageCache.decodeImage(from: fallback.data, maxPixel: 360, preferHDR: false))
            XCTAssertFalse(thumbImg.isHighDynamicRange)
            throw XCTSkip("Simulator runtime does not synthesize ISO Gain Maps via CIContext(.hdrImage)")
        }

        // Verify the Gain Map-preserving encoder itself produces a valid ISO/Apple Gain Map container
        let directHDR = try XCTUnwrap(GalleryImageCache.encodeHDRGainMapPreview(
            sdrCI: CIImage(cgImage: sdrCG),
            hdrCI: hdrCI,
            maxPixel: 1620,
            heicQuality: GalleryImageCache.hdHEICQuality
        ))
        XCTAssertTrue(GalleryImageCache.hasHDRGainMap(in: directHDR.data))

        // Round-trip through encodeHDImage; enforce full HDR assertions when runtime supports .expandToHDR
        let srcExpCI = CIImage(data: hdrJPEG, options: [.applyOrientationProperty: true, .expandToHDR: true])
        let srcHeadroom = srcExpCI?.contentHeadroom ?? 1.0
        let encoded = try XCTUnwrap(GalleryImageCache.encodeHDImage(from: hdrJPEG, maxPixel: 1620))
        if srcHeadroom > 1.0 {
            XCTAssertTrue(encoded.decodedImage.isHighDynamicRange)
            XCTAssertTrue(GalleryImageCache.hasHDRGainMap(in: encoded.data))
            let viewerImg = try XCTUnwrap(GalleryImageCache.decodeImage(from: encoded.data, maxPixel: 1620, preferHDR: true))
            XCTAssertTrue(viewerImg.isHighDynamicRange)
        }

        // Grid thumbnail decode stays lightweight SDR
        let thumbImg = try XCTUnwrap(GalleryImageCache.decodeImage(from: directHDR.data, maxPixel: 360, preferHDR: false))
        XCTAssertFalse(thumbImg.isHighDynamicRange)
    }
}
