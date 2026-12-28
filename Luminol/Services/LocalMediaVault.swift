import Foundation
import UIKit
import Photos
import ImageIO
import AVFoundation
import Synchronization

/// Durable, non-LRU-evicted media storage rooted in `Application Support/LuminolLibrary/`.
/// Explicitly excluded from iCloud device backups (`isExcludedFromBackup = true`).
///   - `thumbs/`    : Two-tier persistent thumbnails: low-res `.jpg` -> HD `_hd.heic`
///   - `originals/` : App-private originals copied on Favorite / Collection
final class LocalMediaVault: @unchecked Sendable {
    static let shared = LocalMediaVault()

    let rootURL: URL
    let thumbsDir: URL
    let originalsDir: URL

    private let ioQueue = DispatchQueue(label: "com.lumimod.luminol.vault.io", qos: .utility)

    private convenience init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.init(rootURL: appSupport.appendingPathComponent("LuminolLibrary", isDirectory: true))
    }

    init(rootURL: URL) {
        self.rootURL = rootURL
        self.thumbsDir = rootURL.appendingPathComponent("thumbs", isDirectory: true)
        self.originalsDir = rootURL.appendingPathComponent("originals", isDirectory: true)

        for d in [rootURL, thumbsDir, originalsDir] {
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        var mutable = rootURL
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? mutable.setResourceValues(rv)
        // Reclaim any orphaned temp files left behind by an unclean process termination.
        if let files = try? FileManager.default.contentsOfDirectory(at: originalsDir, includingPropertiesForKeys: nil) {
            for url in files where url.pathExtension.lowercased() == "tmp" {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    // MARK: - Persistent Streamed Thumbnails (Two-Tier: Low-Res .jpg -> HD _hd.heic)

    func persistentThumbURL(for hash: String) -> URL {
        thumbsDir.appendingPathComponent("\(GalleryImageCache.safeName(hash)).jpg")
    }

    func persistentHDThumbURL(for hash: String) -> URL? {
        let url = thumbsDir.appendingPathComponent("\(GalleryImageCache.safeName(hash))_hd.heic")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func hdThumbTargetURL(for hash: String) -> URL {
        thumbsDir.appendingPathComponent("\(GalleryImageCache.safeName(hash))_hd.heic")
    }

    func hasPersistentHDThumb(for hash: String) -> Bool {
        persistentHDThumbURL(for: hash) != nil
    }

    func hasPersistentThumb(for hash: String) -> Bool {
        hasPersistentHDThumb(for: hash) || FileManager.default.fileExists(atPath: persistentThumbURL(for: hash).path)
    }

    func storePersistentThumb(data: Data, for hash: String, sync: Bool = false) {
        let lowURL = persistentThumbURL(for: hash)
        let hdURL = hdThumbTargetURL(for: hash)
        let work = {
            if FileManager.default.fileExists(atPath: hdURL.path) { return }
            try? data.write(to: lowURL, options: .atomic)
        }
        if sync { ioQueue.sync(execute: work) } else { ioQueue.async(execute: work) }
    }

    func storePersistentHDThumb(data: Data, for hash: String, sync: Bool = false) {
        let lowURL = persistentThumbURL(for: hash)
        let hdURL = hdThumbTargetURL(for: hash)
        let work = {
            if (try? data.write(to: hdURL, options: .atomic)) != nil {
                try? FileManager.default.removeItem(at: lowURL)
            }
        }
        if sync { ioQueue.sync(execute: work) } else { ioQueue.async(execute: work) }
    }

    func loadPersistentThumb(for hash: String, maxPixel: Int = 360) -> UIImage? {
        if let hdURL = persistentHDThumbURL(for: hash) {
            return Self.decodeImage(fromFile: hdURL, maxPixel: maxPixel)
        }
        let lowURL = persistentThumbURL(for: hash)
        guard FileManager.default.fileExists(atPath: lowURL.path) else { return nil }
        return Self.decodeImage(fromFile: lowURL, maxPixel: maxPixel)
    }

    func loadPersistentHDThumb(for hash: String, maxPixel: Int = GalleryImageCache.hdMaxPixelSize) -> UIImage? {
        guard let hdURL = persistentHDThumbURL(for: hash) else { return nil }
        return Self.decodeImage(fromFile: hdURL, maxPixel: maxPixel, preferHDR: true)
    }

    func deletePersistentThumb(for hash: String, sync: Bool = false) {
        let lowURL = persistentThumbURL(for: hash)
        let hdURL = hdThumbTargetURL(for: hash)
        let legacyHDURL = thumbsDir.appendingPathComponent("\(GalleryImageCache.safeName(hash))_hd.jpg")
        let work = {
            try? FileManager.default.removeItem(at: lowURL)
            try? FileManager.default.removeItem(at: hdURL)
            try? FileManager.default.removeItem(at: legacyHDURL)
        }
        if sync { ioQueue.sync(execute: work) } else { ioQueue.async(execute: work) }
    }

    func deletePersistentThumbs(for hashes: [String], completion: (() -> Void)? = nil) {
        ioQueue.async { [weak self] in
            guard let self else { return }
            let fm = FileManager.default
            for h in hashes {
                let name = GalleryImageCache.safeName(h)
                try? fm.removeItem(at: self.persistentThumbURL(for: h))
                try? fm.removeItem(at: self.hdThumbTargetURL(for: h))
                try? fm.removeItem(at: self.thumbsDir.appendingPathComponent("\(name)_hd.jpg"))
            }
            if let completion {
                DispatchQueue.main.async(execute: completion)
            }
        }
    }

    // MARK: - App Private Vault Originals

    func destinationURLForVault(assetHash: String, ext: String) -> (url: URL, relPath: String) {
        let safeExt = ext.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        let fileName = "\(GalleryImageCache.safeName(assetHash)).\(safeExt.isEmpty ? "JPG" : safeExt)"
        return (originalsDir.appendingPathComponent(fileName), "originals/\(fileName)")
    }

    func vaultOriginalURL(relPath: String) -> URL {
        let candidate = rootURL.appendingPathComponent(relPath).standardizedFileURL
        let basePrefix = originalsDir.standardizedFileURL.path + "/"
        if candidate.path.hasPrefix(basePrefix) {
            return candidate
        }
        let fallbackName = URL(fileURLWithPath: relPath).lastPathComponent
        let safe = (fallbackName == "." || fallbackName == ".." || fallbackName.isEmpty) ? "_invalid_" : fallbackName
        return originalsDir.appendingPathComponent(safe)
    }

    private func isSafeVaultRelPath(_ relPath: String?) -> Bool {
        guard let relPath, !relPath.isEmpty else { return false }
        let candidate = rootURL.appendingPathComponent(relPath).standardizedFileURL
        let basePrefix = originalsDir.standardizedFileURL.path + "/"
        return candidate.path.hasPrefix(basePrefix)
    }

    func vaultOriginalExists(relPath: String?) -> Bool {
        guard isSafeVaultRelPath(relPath), let relPath else { return false }
        return FileManager.default.fileExists(atPath: vaultOriginalURL(relPath: relPath).path)
    }

    func deleteVaultOriginal(relPath: String?) {
        guard isSafeVaultRelPath(relPath), let relPath else { return }
        let url = vaultOriginalURL(relPath: relPath)
        ioQueue.async {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func loadVaultThumbnail(relPath: String, isVideo: Bool, maxPixel: Int = 360) -> UIImage? {
        let url = vaultOriginalURL(relPath: relPath)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return isVideo ? Self.extractVideoFrame(url: url, maxPixel: maxPixel) : Self.decodeImage(fromFile: url, maxPixel: maxPixel)
    }

    func loadVaultPreview(relPath: String, isVideo: Bool, maxPixel: Int = 2200) -> UIImage? {
        let url = vaultOriginalURL(relPath: relPath)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return isVideo ? Self.extractVideoFrame(url: url, maxPixel: maxPixel) : Self.decodeImage(fromFile: url, maxPixel: maxPixel, preferHDR: true)
    }

    // MARK: - Apple Photos Asset Loading (iOS 18+)

    func loadImageFromPhotos(
        localIdentifier: String,
        targetSize: CGSize,
        deliveryMode: PHImageRequestOptionsDeliveryMode = .highQualityFormat
    ) async -> UIImage? {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let phAsset = assets.firstObject else { return nil }

        if deliveryMode == .highQualityFormat, phAsset.mediaType == .image {
            let maxPx = max(360, Int(max(targetSize.width, targetSize.height).rounded()))
            let hdrImg: UIImage? = await withCheckedContinuation { cont in
                let opts = PHImageRequestOptions()
                opts.deliveryMode = .highQualityFormat
                opts.version = .current
                opts.isNetworkAccessAllowed = true
                opts.isSynchronous = false
                let resumed = Atomic<Bool>(false)
                PHImageManager.default().requestImageDataAndOrientation(for: phAsset, options: opts) { data, _, _, _ in
                    guard !resumed.exchange(true, ordering: .acquiringAndReleasing) else { return }
                    guard let data else {
                        cont.resume(returning: nil)
                        return
                    }
                    DispatchQueue.global(qos: .userInitiated).async {
                        cont.resume(returning: GalleryImageCache.decodeImage(from: data, maxPixel: maxPx, preferHDR: true))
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
            let resumed = Atomic<Bool>(false)
            PHImageManager.default().requestImage(
                for: phAsset,
                targetSize: targetSize,
                contentMode: .aspectFit,
                options: opts
            ) { img, info in
                let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                let isTerminal = (info?[PHImageCancelledKey] as? Bool) == true || info?[PHImageErrorKey] != nil
                if deliveryMode == .highQualityFormat && isDegraded && !isTerminal { return }
                guard !resumed.exchange(true, ordering: .acquiringAndReleasing) else { return }
                cont.resume(returning: img)
            }
        }
    }

    func extractExifFromPhotos(localIdentifier: String, objID: UInt32) async -> PhotoExifMetadata? {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let phAsset = assets.firstObject, phAsset.mediaType == .image else { return nil }
        return await withCheckedContinuation { cont in
            let opts = PHImageRequestOptions()
            opts.deliveryMode = .highQualityFormat
            opts.version = .current
            opts.isNetworkAccessAllowed = false
            opts.isSynchronous = false
            let resumed = Atomic<Bool>(false)
            PHImageManager.default().requestImageDataAndOrientation(for: phAsset, options: opts) { data, _, _, _ in
                if resumed.exchange(true, ordering: .acquiringAndReleasing) { return }
                guard let data else {
                    cont.resume(returning: nil)
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    cont.resume(returning: GalleryImageCache.extractExifFromImageData(data, objID: objID))
                }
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
            if preferHDR, let hdr = GalleryImageCache.decodeHDRImage(url: url, maxPixel: maxPixel) {
                return hdr
            }
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return GalleryImageCache.decodeImage(fromSource: src, maxPixel: maxPixel)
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
}
