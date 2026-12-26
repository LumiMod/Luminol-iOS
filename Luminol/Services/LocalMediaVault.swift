import Foundation
import UIKit
import Photos
import ImageIO
import AVFoundation

/// Durable, non-LRU-evicted media storage rooted in `Application Support/LuminolLibrary/`.
/// Explicitly excluded from iCloud device backups (`isExcludedFromBackup = true`).
///   - `thumbs/`          : Two-tier persistent thumbnails: low-res `.jpg` + HD `_hd.heic`/`_hd.jpg`
///                          (1620×1080 HEIC replaces low-res `.jpg`; never auto-evicted; toggleable)
///   - `originals/`       : App-private originals copied on Favorite / Collection (never pollutes Apple Photos)
///   - `pinned_previews/` : Crisp 1620×1080 HEIC/JPG fallback previews for Photos-downloaded assets
final class LocalMediaVault: @unchecked Sendable {
    static let shared = LocalMediaVault()

    let rootURL: URL
    let thumbsDir: URL
    let originalsDir: URL
    let pinnedPreviewsDir: URL

    private let ioQueue = DispatchQueue(label: "com.lumimod.luminol.vault.io", qos: .utility)

    private convenience init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.init(rootURL: appSupport.appendingPathComponent("LuminolLibrary", isDirectory: true))
    }

    init(rootURL: URL) {
        self.rootURL = rootURL
        self.thumbsDir = rootURL.appendingPathComponent("thumbs", isDirectory: true)
        self.originalsDir = rootURL.appendingPathComponent("originals", isDirectory: true)
        self.pinnedPreviewsDir = rootURL.appendingPathComponent("pinned_previews", isDirectory: true)

        for d in [rootURL, thumbsDir, originalsDir, pinnedPreviewsDir] {
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        excludeFromBackup(rootURL)
    }

    private func excludeFromBackup(_ url: URL) {
        var mutable = url
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? mutable.setResourceValues(rv)
    }

    // MARK: - Persistent Streamed Thumbnails (Two-Tier: Low-Res .jpg -> HD _hd.heic/_hd.jpg)

    func persistentThumbURL(for hash: String) -> URL {
        thumbsDir.appendingPathComponent("\(Self.safeName(hash)).jpg")
    }

    private func persistentHDThumbHEICURL(for hash: String) -> URL {
        thumbsDir.appendingPathComponent("\(Self.safeName(hash))_hd.heic")
    }

    private func persistentHDThumbJPGURL(for hash: String) -> URL {
        thumbsDir.appendingPathComponent("\(Self.safeName(hash))_hd.jpg")
    }

    func persistentHDThumbURL(for hash: String) -> URL? {
        let fm = FileManager.default
        let heic = persistentHDThumbHEICURL(for: hash)
        if fm.fileExists(atPath: heic.path) { return heic }
        let jpg = persistentHDThumbJPGURL(for: hash)
        if fm.fileExists(atPath: jpg.path) { return jpg }
        return nil
    }

    func hasPersistentHDThumb(for hash: String) -> Bool {
        persistentHDThumbURL(for: hash) != nil
    }

    func hasPersistentThumb(for hash: String) -> Bool {
        hasPersistentHDThumb(for: hash) || FileManager.default.fileExists(atPath: persistentThumbURL(for: hash).path)
    }

    func storePersistentThumb(data: Data, for hash: String, sync: Bool = false) {
        let lowURL = persistentThumbURL(for: hash)
        let hdHEIC = persistentHDThumbHEICURL(for: hash)
        let hdJPG = persistentHDThumbJPGURL(for: hash)
        let work = {
            let fm = FileManager.default
            // Never downgrade or duplicate an already-upgraded HD thumbnail.
            if fm.fileExists(atPath: hdHEIC.path) || fm.fileExists(atPath: hdJPG.path) {
                return
            }
            try? data.write(to: lowURL, options: .atomic)
        }
        if sync {
            ioQueue.sync(execute: work)
        } else {
            ioQueue.async(execute: work)
        }
    }

    func storePersistentHDThumb(data: Data, isHEIC: Bool, for hash: String, sync: Bool = false) {
        let lowURL = persistentThumbURL(for: hash)
        let hdHEIC = persistentHDThumbHEICURL(for: hash)
        let hdJPG = persistentHDThumbJPGURL(for: hash)
        let target = isHEIC ? hdHEIC : hdJPG
        let altHD = isHEIC ? hdJPG : hdHEIC
        let work = {
            try? data.write(to: target, options: .atomic)
            try? FileManager.default.removeItem(at: lowURL)
            try? FileManager.default.removeItem(at: altHD)
        }
        if sync {
            ioQueue.sync(execute: work)
        } else {
            ioQueue.async(execute: work)
        }
    }

    func loadPersistentThumb(for hash: String, maxPixel: Int = 360) -> UIImage? {
        if let hdURL = persistentHDThumbURL(for: hash) {
            return Self.decodeImage(fromFile: hdURL, maxPixel: maxPixel)
        }
        let lowURL = persistentThumbURL(for: hash)
        guard FileManager.default.fileExists(atPath: lowURL.path) else { return nil }
        return Self.decodeImage(fromFile: lowURL, maxPixel: maxPixel)
    }

    /// Loads ONLY an upgraded HD thumbnail (`_hd.heic` / `_hd.jpg`).
    /// Never falls back to the low-res 160×120 `.jpg` placeholder.
    func loadPersistentHDThumb(for hash: String, maxPixel: Int = GalleryImageCache.hdMaxPixelSize) -> UIImage? {
        guard let hdURL = persistentHDThumbURL(for: hash) else { return nil }
        return Self.decodeImage(fromFile: hdURL, maxPixel: maxPixel)
    }

    func deletePersistentThumb(for hash: String, sync: Bool = false) {
        let lowURL = persistentThumbURL(for: hash)
        let hdHEIC = persistentHDThumbHEICURL(for: hash)
        let hdJPG = persistentHDThumbJPGURL(for: hash)
        let work = {
            let fm = FileManager.default
            try? fm.removeItem(at: lowURL)
            try? fm.removeItem(at: hdHEIC)
            try? fm.removeItem(at: hdJPG)
        }
        if sync {
            ioQueue.sync(execute: work)
        } else {
            ioQueue.async(execute: work)
        }
    }

    func deletePersistentThumbs(for hashes: [String], completion: (() -> Void)? = nil) {
        ioQueue.async { [weak self] in
            guard let self else { return }
            let fm = FileManager.default
            for h in hashes {
                try? fm.removeItem(at: self.persistentThumbURL(for: h))
                try? fm.removeItem(at: self.persistentHDThumbHEICURL(for: h))
                try? fm.removeItem(at: self.persistentHDThumbJPGURL(for: h))
            }
            if let completion {
                DispatchQueue.main.async(execute: completion)
            }
        }
    }

    // MARK: - App Private Vault Originals (Favorites / Collections auto-copies)

    func destinationURLForVault(assetHash: String, ext: String) -> (url: URL, relPath: String) {
        let safeExt = ext.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        let fileName = "\(Self.safeName(assetHash)).\(safeExt.isEmpty ? "JPG" : safeExt)"
        return (originalsDir.appendingPathComponent(fileName), "originals/\(fileName)")
    }

    func vaultOriginalURL(relPath: String) -> URL {
        rootURL.appendingPathComponent(relPath)
    }

    func vaultOriginalExists(relPath: String?) -> Bool {
        guard let relPath, !relPath.isEmpty else { return false }
        return FileManager.default.fileExists(atPath: vaultOriginalURL(relPath: relPath).path)
    }

    func deleteVaultOriginal(relPath: String?) {
        guard let relPath, !relPath.isEmpty else { return }
        let url = vaultOriginalURL(relPath: relPath)
        ioQueue.async {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func loadVaultThumbnail(relPath: String, isVideo: Bool, maxPixel: Int = 360) -> UIImage? {
        let url = vaultOriginalURL(relPath: relPath)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        if isVideo {
            return Self.extractVideoFrame(url: url, maxPixel: maxPixel)
        }
        return Self.decodeImage(fromFile: url, maxPixel: maxPixel)
    }

    func loadVaultPreview(relPath: String, isVideo: Bool, maxPixel: Int = 2200) -> UIImage? {
        let url = vaultOriginalURL(relPath: relPath)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        if isVideo {
            return Self.extractVideoFrame(url: url, maxPixel: maxPixel)
        }
        return Self.decodeImage(fromFile: url, maxPixel: maxPixel)
    }

    // MARK: - Pinned Previews (Fast Offline Review for Photos-Saved Assets)

    func pinnedPreviewURL(for hash: String) -> URL {
        pinnedPreviewsDir.appendingPathComponent("\(Self.safeName(hash)).jpg")
    }

    private func pinnedPreviewHEICURL(for hash: String) -> URL {
        pinnedPreviewsDir.appendingPathComponent("\(Self.safeName(hash)).heic")
    }

    func pinnedPreviewExistingURL(for hash: String) -> URL? {
        let fm = FileManager.default
        let heic = pinnedPreviewHEICURL(for: hash)
        if fm.fileExists(atPath: heic.path) { return heic }
        let jpg = pinnedPreviewURL(for: hash)
        if fm.fileExists(atPath: jpg.path) { return jpg }
        return nil
    }

    func storePinnedPreview(data: Data, isHEIC: Bool = false, for hash: String) {
        let target = isHEIC ? pinnedPreviewHEICURL(for: hash) : pinnedPreviewURL(for: hash)
        let alt = isHEIC ? pinnedPreviewURL(for: hash) : pinnedPreviewHEICURL(for: hash)
        ioQueue.async {
            try? data.write(to: target, options: .atomic)
            try? FileManager.default.removeItem(at: alt)
        }
    }

    func loadPinnedPreview(for hash: String, maxPixel: Int = GalleryImageCache.hdMaxPixelSize) -> UIImage? {
        guard let url = pinnedPreviewExistingURL(for: hash) else { return nil }
        return Self.decodeImage(fromFile: url, maxPixel: maxPixel)
    }

    func deletePinnedPreview(for hash: String) {
        let heic = pinnedPreviewHEICURL(for: hash)
        let jpg = pinnedPreviewURL(for: hash)
        ioQueue.async {
            try? FileManager.default.removeItem(at: heic)
            try? FileManager.default.removeItem(at: jpg)
        }
    }

    // MARK: - Apple Photos Asset Loading (Zero-Redundancy Offline Playback)

    func loadImageFromPhotos(
        localIdentifier: String,
        targetSize: CGSize,
        deliveryMode: PHImageRequestOptionsDeliveryMode = .highQualityFormat
    ) async -> UIImage? {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let phAsset = assets.firstObject else { return nil }
        return await withCheckedContinuation { cont in
            let opts = PHImageRequestOptions()
            opts.deliveryMode = deliveryMode
            opts.resizeMode = .fast
            opts.isNetworkAccessAllowed = true
            opts.isSynchronous = false
            var resumed = false
            PHImageManager.default().requestImage(
                for: phAsset,
                targetSize: targetSize,
                contentMode: .aspectFit,
                options: opts
            ) { img, info in
                if resumed { return }
                let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                if deliveryMode == .highQualityFormat && isDegraded {
                    return
                }
                resumed = true
                cont.resume(returning: img)
            }
        }
    }

    func exportPhotosAssetToTemp(localIdentifier: String, preferredFileName: String) async -> URL? {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let phAsset = assets.firstObject else { return nil }
        let resources = PHAssetResource.assetResources(for: phAsset)
        guard let resource = resources.first(where: { $0.type == .photo || $0.type == .video || $0.type == .fullSizePhoto }) ?? resources.first else {
            return nil
        }
        let shareDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LuminolShare-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
        let dst = shareDir.appendingPathComponent(preferredFileName)
        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = true
        return await withCheckedContinuation { cont in
            PHAssetResourceManager.default().writeData(for: resource, toFile: dst, options: opts) { err in
                if err == nil {
                    cont.resume(returning: dst)
                } else {
                    try? FileManager.default.removeItem(at: shareDir)
                    cont.resume(returning: nil)
                }
            }
        }
    }

    // MARK: - Storage Accounting

    func storageBreakdown(ephemeralCacheBytes: Int64, orphanedDeletedThumbCount: Int) -> VaultStorageBreakdown {
        VaultStorageBreakdown(
            persistentThumbsBytes: Self.directorySize(thumbsDir),
            vaultOriginalsBytes: Self.directorySize(originalsDir),
            pinnedPreviewsBytes: Self.directorySize(pinnedPreviewsDir),
            ephemeralCacheBytes: ephemeralCacheBytes,
            orphanedDeletedThumbCount: orphanedDeletedThumbCount
        )
    }

    private static func directorySize(_ dir: URL) -> Int64 {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for u in urls {
            if let sz = try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(sz)
            }
        }
        return total
    }

    static func decodeImage(fromFile url: URL, maxPixel: Int) -> UIImage? {
        autoreleasepool {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                return UIImage(cgImage: cg)
            }
            return nil
        }
    }

    static func extractVideoFrame(url: URL, maxPixel: Int) -> UIImage? {
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        guard let cg = try? gen.copyCGImage(at: .zero, actualTime: nil) else { return nil }
        return UIImage(cgImage: cg)
    }

    private static func safeName(_ key: String) -> String {
        key.map { ch in
            (ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-")) ? ch : "_"
        }.reduce(into: "") { $0.append($1) }
    }
}
