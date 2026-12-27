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
            if (try? data.write(to: target, options: .atomic)) != nil {
                try? FileManager.default.removeItem(at: lowURL)
                try? FileManager.default.removeItem(at: altHD)
            }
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
        return Self.decodeImage(fromFile: hdURL, maxPixel: maxPixel, preferHDR: true)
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

    private func isInsideOriginalsDir(_ url: URL) -> Bool {
        let base = originalsDir.standardizedFileURL.path
        let prefix = base.hasSuffix("/") ? base : (base + "/")
        return url.standardizedFileURL.path.hasPrefix(prefix)
    }

    func vaultOriginalURL(relPath: String) -> URL {
        let candidate = rootURL.appendingPathComponent(relPath).standardizedFileURL
        if isInsideOriginalsDir(candidate) {
            return candidate
        }
        // Fail closed for path traversal attempts without throwing across call sites.
        return originalsDir.appendingPathComponent("_invalid_")
    }

    func vaultOriginalExists(relPath: String?) -> Bool {
        guard let relPath, !relPath.isEmpty else { return false }
        let url = vaultOriginalURL(relPath: relPath)
        guard isInsideOriginalsDir(url) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    func deleteVaultOriginal(relPath: String?) {
        guard let relPath, !relPath.isEmpty else { return }
        let url = vaultOriginalURL(relPath: relPath)
        guard isInsideOriginalsDir(url) else { return }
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
        return Self.decodeImage(fromFile: url, maxPixel: maxPixel, preferHDR: true)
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
            if (try? data.write(to: target, options: .atomic)) != nil {
                try? FileManager.default.removeItem(at: alt)
            }
        }
    }

    /// Reuses an already-encoded `_hd.heic`/`_hd.jpg` thumbnail as the pinned preview atomically
    /// inside `ioQueue` without deleting any existing pinned preview first.
    @discardableResult
    func copyPersistentHDThumbToPinnedPreview(for hash: String, sync: Bool = false) -> Bool {
        let work: () -> Bool = { [self] in
            guard let src = self.persistentHDThumbURL(for: hash),
                  let data = try? Data(contentsOf: src) else {
                return false
            }
            let isHEIC = src.pathExtension.lowercased() == "heic"
            let target = isHEIC ? self.pinnedPreviewHEICURL(for: hash) : self.pinnedPreviewURL(for: hash)
            let alt = isHEIC ? self.pinnedPreviewURL(for: hash) : self.pinnedPreviewHEICURL(for: hash)
            guard (try? data.write(to: target, options: .atomic)) != nil else {
                return false
            }
            try? FileManager.default.removeItem(at: alt)
            return true
        }
        if sync {
            return ioQueue.sync(execute: work)
        } else {
            ioQueue.async { _ = work() }
            return false
        }
    }

    func copyPersistentHDThumbToPinnedPreviewAsync(for hash: String) async -> Bool {
        await withCheckedContinuation { cont in
            ioQueue.async { [self] in
                guard let src = self.persistentHDThumbURL(for: hash),
                      let data = try? Data(contentsOf: src) else {
                    cont.resume(returning: false)
                    return
                }
                let isHEIC = src.pathExtension.lowercased() == "heic"
                let target = isHEIC ? self.pinnedPreviewHEICURL(for: hash) : self.pinnedPreviewURL(for: hash)
                let alt = isHEIC ? self.pinnedPreviewURL(for: hash) : self.pinnedPreviewHEICURL(for: hash)
                guard (try? data.write(to: target, options: .atomic)) != nil else {
                    cont.resume(returning: false)
                    return
                }
                try? FileManager.default.removeItem(at: alt)
                cont.resume(returning: true)
            }
        }
    }

    func loadPinnedPreview(for hash: String, maxPixel: Int = GalleryImageCache.hdMaxPixelSize) -> UIImage? {
        guard let url = pinnedPreviewExistingURL(for: hash) else { return nil }
        return Self.decodeImage(fromFile: url, maxPixel: maxPixel, preferHDR: true)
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

        // For full-screen still review on iOS 17+, decode raw asset bytes via ImageIO with
        // kCGImageSourceDecodeToHDR so Gain Map HDR photos match Apple Photos EDR brightness.
        if #available(iOS 17.0, *),
           deliveryMode == .highQualityFormat,
           phAsset.mediaType == .image {
            let maxPx = max(360, Int(max(targetSize.width, targetSize.height).rounded()))
            let hdrImg: UIImage? = await withCheckedContinuation { cont in
                let opts = PHImageRequestOptions()
                opts.deliveryMode = .highQualityFormat
                opts.version = .current
                opts.isNetworkAccessAllowed = true
                opts.isSynchronous = false
                var resumed = false
                PHImageManager.default().requestImageDataAndOrientation(for: phAsset, options: opts) { data, _, _, _ in
                    if resumed { return }
                    resumed = true
                    guard let data else {
                        cont.resume(returning: nil)
                        return
                    }
                    DispatchQueue.global(qos: .userInitiated).async {
                        let decoded = GalleryImageCache.decodeImage(from: data, maxPixel: maxPx, preferHDR: true)
                        cont.resume(returning: decoded)
                    }
                }
            }
            if let hdrImg { return hdrImg }
        }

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
        ioQueue.sync {
            VaultStorageBreakdown(
                persistentThumbsBytes: Self.directorySize(thumbsDir),
                vaultOriginalsBytes: Self.directorySize(originalsDir),
                pinnedPreviewsBytes: Self.directorySize(pinnedPreviewsDir),
                ephemeralCacheBytes: ephemeralCacheBytes,
                orphanedDeletedThumbCount: orphanedDeletedThumbCount
            )
        }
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

    static func decodeImage(fromFile url: URL, maxPixel: Int, preferHDR: Bool = false) -> UIImage? {
        autoreleasepool {
            if preferHDR, #available(iOS 17.0, *) {
                if let hdr = GalleryImageCache.decodeHDRImage(url: url, maxPixel: maxPixel) {
                    return hdr
                }
            }
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return GalleryImageCache.decodeImage(fromSource: src, maxPixel: maxPixel, preferHDR: false)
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
