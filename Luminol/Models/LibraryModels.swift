import Foundation
import CryptoKit

/// Deterministic, timezone-independent SHA-256 asset identity & streaming file digest helper.
enum PhotoAssetHash {
    /// Computes the canonical 32-char lowercase hex asset fingerprint (first 16 bytes of SHA-256).
    /// Intentionally excludes ephemeral `objID` and `slotIndex` so:
    ///   - New photos shifting `objID`s never invalidate thumbnails, EXIF, or collections.
    ///   - Swapping the same SD card between SD1 and SD2 keeps 100% identity continuity.
    ///   - Dual-slot backup copies merge cleanly into one logical asset.
    ///   - Traveling across timezones never breaks hashes (uses raw `YYYYMMDD_HHMMSS` wall-clock).
    static func compute(
        dirName: String,
        stem: String,
        mediaType: CameraMediaType,
        jpgSize: UInt64,
        rawSize: UInt64,
        captureWallClock: String
    ) -> String {
        let family = mediaType.isVideo ? "V" : "S"
        let canonical = "v2|\(dirName.uppercased())|\(stem.uppercased())|\(family)|\(jpgSize)|\(rawSize)|\(captureWallClock)"
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Secondary match key used during catalog reconciliation to recognize the same logical photo
    /// when e.g. only the `.RW2` sidecar of a RAW+JPG pair was deleted on camera.
    static func secondaryMatchKey(
        dirName: String,
        stem: String,
        captureWallClock: String,
        jpgSize: UInt64
    ) -> String {
        "\(dirName.uppercased())|\(stem.uppercased())|\(captureWallClock)|\(jpgSize)"
    }

    /// Parses a `YYYYMMDD_HHMMSS` wall-clock string into a `Date` using the specified calendar (defaults to current).
    static func date(from wallClock: String, calendar: Calendar = .current) -> Date {
        let clean = wallClock.replacingOccurrences(of: "_", with: "")
        guard clean.count >= 14,
              let y = Int(clean.prefix(4)),
              let mo = Int(clean.dropFirst(4).prefix(2)),
              let d = Int(clean.dropFirst(6).prefix(2)),
              let h = Int(clean.dropFirst(8).prefix(2)),
              let mi = Int(clean.dropFirst(10).prefix(2)),
              let s = Int(clean.dropFirst(12).prefix(2)) else {
            return Date(timeIntervalSince1970: 0)
        }
        var comps = DateComponents()
        comps.year = (2000...2099).contains(y) ? y : 2026
        comps.month = (1...12).contains(mo) ? mo : 1
        comps.day = (1...31).contains(d) ? d : 1
        comps.hour = (0...23).contains(h) ? h : 0
        comps.minute = (0...59).contains(mi) ? mi : 0
        comps.second = (0...59).contains(s) ? s : 0
        return calendar.date(from: comps) ?? Date(timeIntervalSince1970: 0)
    }

    static func wallClock(from date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d%02d%02d_%02d%02d%02d",
            c.year ?? 2026, c.month ?? 1, c.day ?? 1,
            c.hour ?? 0, c.minute ?? 0, c.second ?? 0
        )
    }

    /// Streams a file on disk through SHA-256 with constant ~1 MB memory footprint.
    static func sha256File(url: URL) -> String? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        var hasher = SHA256()
        let chunkSize = 1024 * 1024
        while true {
            let chunk: Data
            do {
                guard let data = try fh.read(upToCount: chunkSize), !data.isEmpty else { break }
                chunk = data
            } catch {
                return nil
            }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

enum CameraPresenceStatus: Int, Codable, Hashable {
    case offline = 0
    case presentOnCamera = 1
    case deletedOnCamera = 2
    case offlineOtherCard = 3
}

enum LocalCopyState: Int, Codable, Hashable {
    case none = 0
    case queued = 1
    case downloading = 2
    case ready = 3
    case failed = 4
}

enum VaultMediaKind: Int, Codable, Hashable {
    case none = 0
    case jpg = 1
    case raw = 2
    case video = 3
}

enum CollectionKind: Int, Codable, Hashable {
    case favorites = 1
    case userAlbum = 2
}

enum CollectionSortMode: Int, Codable, CaseIterable, Identifiable {
    case captureDesc = 0
    case captureAsc = 1
    case addedDesc = 2
    case manual = 3

    var id: Int { rawValue }

    func title(in lang: AppLanguage) -> String {
        switch self {
        case .captureDesc: return lang.t("Newest First", "按拍摄时间（新→旧）")
        case .captureAsc:  return lang.t("Oldest First", "按拍摄时间（旧→新）")
        case .addedDesc:   return lang.t("Recently Added", "按加入时间")
        case .manual:      return lang.t("Custom Order", "手动排序")
        }
    }
}

enum DownloadedFilterMode: Int, CaseIterable, Identifiable {
    case all = 0
    case inPhotos = 1
    case inApp = 2
    case rawAndVideo = 3

    var id: Int { rawValue }

    func title(in lang: AppLanguage) -> String {
        switch self {
        case .all:         return lang.t("All", "全部")
        case .inPhotos:    return lang.t("Photos", "系统相册")
        case .inApp:       return lang.t("In-App", "App 副本")
        case .rawAndVideo: return lang.t("RAW/Video", "RAW/视频")
        }
    }
}

struct LiveCameraRef: Hashable {
    let objID: UInt32
    let slotIndex: Int
    let mediaType: CameraMediaType
    let jpgSize: UInt32
    let rawSize: UInt32
    let isProtected: Bool
    let item: CameraPhotoItem
}

struct LibraryAsset: Identifiable, Hashable, Codable {
    let assetHash: String
    var contentSHA256: String?
    var dirName: String
    var stem: String
    var mediaType: CameraMediaType
    var isHSP: Bool
    var jpgSize: UInt64
    var rawSize: UInt64
    var captureWallClock: String
    var captureDate: Date
    var hasGPS: Bool
    var isProtected: Bool

    // Durable thumbnail & local copies
    var hasPersistentThumb: Bool
    var vaultCopyState: LocalCopyState
    var vaultRelPath: String?
    var vaultKind: VaultMediaKind
    var downloadedToPhotos: Bool
    var phAssetLocalID: String?
    var downloadedAt: Date?

    // Camera reconciliation state
    var cameraStatus: CameraPresenceStatus
    var lastSlotIndex: Int
    var lastCameraID: String?
    var lastSeenAt: Date?
    var deletedDetectedAt: Date?

    // Collection denormalized flags
    var isFavorited: Bool
    var collectionCount: Int

    var id: String { assetHash }

    var isLocallyAvailable: Bool {
        downloadedToPhotos || (vaultCopyState == .ready && vaultRelPath != nil)
    }

    var primaryFileName: String {
        switch mediaType {
        case .mp4:     return "\(stem).MP4"
        case .mov:     return "\(stem).MOV"
        case .raw:     return "\(stem).RW2"
        case .jpeg, .rawJpeg:
            return isHSP ? "\(stem).HSP" : "\(stem).JPG"
        }
    }

    var rawFileName: String { "\(stem).RW2" }
    var slotLabel: String { lastSlotIndex == 1 ? "SD2" : "SD1" }
    var primarySizeBytes: UInt32 {
        let val = mediaType == .raw ? rawSize : jpgSize
        return UInt32(min(UInt64(UInt32.max), val))
    }

    var fileExtensionForVault: String {
        switch mediaType {
        case .mp4: return "MP4"
        case .mov: return "MOV"
        case .raw: return "RW2"
        case .jpeg, .rawJpeg:
            return isHSP ? "HSP" : "JPG"
        }
    }

    func toCameraPhotoItem(liveRef: LiveCameraRef? = nil) -> CameraPhotoItem {
        if let liveRef { return liveRef.item }
        return CameraPhotoItem(
            objID: 0,
            slotIndex: lastSlotIndex,
            mediaType: mediaType,
            stem: stem,
            dirName: dirName,
            jpgSize: UInt32(min(UInt64(UInt32.max), jpgSize)),
            rawSize: UInt32(min(UInt64(UInt32.max), rawSize)),
            captureDate: captureDate,
            captureWallClock: captureWallClock,
            isHSP: isHSP,
            knownHasGPS: hasGPS,
            isProtected: isProtected
        )
    }

    /// Strict 4-level deterministic total-order comparator (newest first, zero ties).
    static func compareCaptureDesc(_ a: LibraryAsset, _ b: LibraryAsset) -> Bool {
        if a.captureWallClock != b.captureWallClock {
            return a.captureWallClock > b.captureWallClock
        }
        let dirCmp = a.dirName.compare(b.dirName, options: [.numeric, .caseInsensitive])
        if dirCmp != .orderedSame {
            return dirCmp == .orderedDescending
        }
        let stemCmp = a.stem.compare(b.stem, options: [.numeric, .caseInsensitive])
        if stemCmp != .orderedSame {
            return stemCmp == .orderedDescending
        }
        return a.assetHash > b.assetHash
    }

    static func compareCaptureAsc(_ a: LibraryAsset, _ b: LibraryAsset) -> Bool {
        if a.assetHash == b.assetHash { return false }
        return !compareCaptureDesc(a, b)
    }
}

struct PhotoCollection: Identifiable, Hashable, Codable {
    static let favoritesID = "system.favorites"

    let id: String
    let kind: CollectionKind
    var title: String
    var coverAssetHash: String?
    var sortMode: CollectionSortMode
    let createdAt: Date
    var updatedAt: Date
    var itemCount: Int

    var isFavorites: Bool { id == Self.favoritesID || kind == .favorites }

    func displayTitle(in lang: AppLanguage) -> String {
        isFavorites ? lang.t("Favorites", "个人收藏") : title
    }
}

struct ReconciliationResult {
    let addedHashes: [String]
    let deletedHashes: [String]
    let differentCardDetected: Bool
    let pendingAutoCopyHashes: [String]
    let hashAliases: [String: String] // cameraHash -> canonical DB assetHash (for RAW+JPG sidecar deletion)
}

struct VaultStorageBreakdown: Equatable {
    let persistentThumbsBytes: Int64
    let vaultOriginalsBytes: Int64
    let pinnedPreviewsBytes: Int64
    let ephemeralCacheBytes: Int64
    let orphanedDeletedThumbCount: Int

    static let zero = VaultStorageBreakdown(
        persistentThumbsBytes: 0,
        vaultOriginalsBytes: 0,
        pinnedPreviewsBytes: 0,
        ephemeralCacheBytes: 0,
        orphanedDeletedThumbCount: 0
    )
}
