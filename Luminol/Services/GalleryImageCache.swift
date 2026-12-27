import Foundation
import UIKit
import ImageIO
import CoreImage
import CoreLocation
import UniformTypeIdentifiers

/// Thread-safe, strictly byte-bounded in-memory LRU cache (never writes to disk).
final class InMemoryDataLRU: @unchecked Sendable {
    let maxBytes: Int

    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    private var lruOrder: [String] = [] // oldest at index 0, most-recently-used at end
    private var _totalBytes: Int = 0

    init(maxBytes: Int) {
        self.maxBytes = max(0, maxBytes)
    }

    var totalBytes: Int {
        lock.lock()
        let v = _totalBytes
        lock.unlock()
        return v
    }

    var count: Int {
        lock.lock()
        let v = storage.count
        lock.unlock()
        return v
    }

    func contains(_ key: String) -> Bool {
        lock.lock()
        let ok = storage[key] != nil
        lock.unlock()
        return ok
    }

    func touch(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        guard storage[key] != nil, let idx = lruOrder.firstIndex(of: key) else { return }
        if idx != lruOrder.count - 1 {
            lruOrder.remove(at: idx)
            lruOrder.append(key)
        }
    }

    func data(for key: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard let value = storage[key] else { return nil }
        if let idx = lruOrder.firstIndex(of: key), idx != lruOrder.count - 1 {
            lruOrder.remove(at: idx)
            lruOrder.append(key)
        }
        return value
    }

    @discardableResult
    func insert(_ data: Data, for key: String) -> Bool {
        guard !data.isEmpty, data.count <= maxBytes else { return false }
        lock.lock()
        defer { lock.unlock() }
        if let existing = storage.removeValue(forKey: key) {
            _totalBytes = max(0, _totalBytes - existing.count)
            if let idx = lruOrder.firstIndex(of: key) {
                lruOrder.remove(at: idx)
            }
        }
        storage[key] = data
        lruOrder.append(key)
        _totalBytes += data.count
        while _totalBytes > maxBytes, !lruOrder.isEmpty {
            let oldestKey = lruOrder.removeFirst()
            if let evicted = storage.removeValue(forKey: oldestKey) {
                _totalBytes = max(0, _totalBytes - evicted.count)
            }
        }
        return true
    }

    func remove(for key: String) {
        lock.lock()
        defer { lock.unlock() }
        if let evicted = storage.removeValue(forKey: key) {
            _totalBytes = max(0, _totalBytes - evicted.count)
            if let idx = lruOrder.firstIndex(of: key) {
                lruOrder.remove(at: idx)
            }
        }
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        storage.removeAll(keepingCapacity: false)
        lruOrder.removeAll(keepingCapacity: false)
        _totalBytes = 0
    }
}

/// 3-Tier Memory-Bounded Caching System for Luminol Gallery:
///   - L1 RAM (`NSCache`): Tight memory caps (24 MB thumbs + 40 MB previews) + auto purge on memory warning
///   - L1.5 RAM (`InMemoryDataLRU`): Strict 100 MiB memory-only LRU of full received JPG bytes (never written to disk)
///   - L2 Persistent Disk (`Caches/LuminolGallery/`): Ephemeral previews (HEIC/JPG, 512 MB LRU) & JSON EXIF
///   - Built-in `ImageIO` HEIC 1620×1080 encoder & EXIF/GPS extractor.
final class GalleryImageCache: @unchecked Sendable {
    static let shared = GalleryImageCache()

    /// Longest-edge cap producing exact 1620×1080 (landscape) / 1080×1620 (portrait) for 3:2 DC-S5 frames.
    static let hdMaxPixelSize: Int = 1620
    static let hdHEICQuality: CGFloat = 0.78
    static let hdJPEGQuality: CGFloat = 0.80
    /// Strict RAM-only cap for keeping received original JPG bytes after HEIC preview encoding.
    static let maxInMemoryJPEGBytes: Int = 100 * 1024 * 1024

    private static let hdrCIContext = CIContext(options: [.cacheIntermediates: false])

    private let thumbMem = NSCache<NSString, UIImage>()
    private let previewMem = NSCache<NSString, UIImage>()
    private let metaMem = NSCache<NSString, BoxedExif>()
    private let fullJpegLRU = InMemoryDataLRU(maxBytes: GalleryImageCache.maxInMemoryJPEGBytes)

    private let ioQueue = DispatchQueue(label: "com.lumimod.luminol.gallery.cache", qos: .utility)
    private let rootURL: URL
    private let thumbsDir: URL
    private let previewsDir: URL
    private let metaDir: URL
    private let maxDiskBytes: Int64 = 512 * 1024 * 1024 // 512 MB
    private var previewWritesSinceTrim: Int = 0
    private var memWarnObserver: NSObjectProtocol?

    private final class BoxedExif: NSObject {
        let value: PhotoExifMetadata
        init(_ v: PhotoExifMetadata) { self.value = v }
    }

    init(rootURL: URL? = nil) {
        thumbMem.totalCostLimit = 24 * 1024 * 1024
        thumbMem.countLimit = 260
        previewMem.totalCostLimit = 40 * 1024 * 1024
        previewMem.countLimit = 5
        metaMem.countLimit = 600

        if let rootURL {
            self.rootURL = rootURL
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            self.rootURL = caches.appendingPathComponent("LuminolGallery", isDirectory: true)
        }
        self.thumbsDir = self.rootURL.appendingPathComponent("thumbs", isDirectory: true)
        self.previewsDir = self.rootURL.appendingPathComponent("previews", isDirectory: true)
        self.metaDir = self.rootURL.appendingPathComponent("meta", isDirectory: true)

        for d in [self.rootURL, thumbsDir, previewsDir, metaDir] {
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        memWarnObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.purgeMemoryCaches()
        }
    }

    func flushIOForTesting() {
        ioQueue.sync {}
    }

    deinit {
        if let memWarnObserver {
            NotificationCenter.default.removeObserver(memWarnObserver)
        }
    }

    func purgeMemoryCaches() {
        thumbMem.removeAllObjects()
        previewMem.removeAllObjects()
        fullJpegLRU.removeAll()
    }

    // MARK: - RAM-Only Full JPEG LRU (100 MiB, Never Written to Disk)

    var inMemoryJPEGBytes: Int {
        fullJpegLRU.totalBytes
    }

    @discardableResult
    func storeInMemoryJPEG(_ data: Data, for key: String) -> Bool {
        fullJpegLRU.insert(data, for: key)
    }

    func inMemoryJPEG(for key: String) -> Data? {
        fullJpegLRU.data(for: key)
    }

    func hasInMemoryJPEG(for key: String) -> Bool {
        fullJpegLRU.contains(key)
    }

    func touchInMemoryJPEG(for key: String) {
        fullJpegLRU.touch(key)
    }

    func removeInMemoryJPEG(for key: String) {
        fullJpegLRU.remove(for: key)
    }

    // MARK: - Thumbnail Cache

    func memoryThumbnail(for key: String) -> UIImage? {
        thumbMem.object(forKey: key as NSString)
    }

    func thumbnail(for key: String) -> UIImage? {
        if let img = thumbMem.object(forKey: key as NSString) { return img }
        // Persistent streamed thumbnails live in Application Support/LuminolLibrary/thumbs/
        if let img = LocalMediaVault.shared.loadPersistentThumb(for: key, maxPixel: 360) {
            thumbMem.setObject(img, forKey: key as NSString, cost: Self.imageCost(img))
            return img
        }
        // Fallback check legacy Caches/thumbs for smooth migration
        let url = thumbsDir.appendingPathComponent("\(Self.safeName(key)).jpg")
        guard let data = try? Data(contentsOf: url),
              let img = Self.decodeImage(from: data, maxPixel: 360) else { return nil }
        thumbMem.setObject(img, forKey: key as NSString, cost: Self.imageCost(img))
        return img
    }

    @discardableResult
    func storeThumbnail(data: Data, for key: String, persistToVault: Bool = true) -> UIImage? {
        guard let img = Self.decodeImage(from: data, maxPixel: 360) else { return nil }
        thumbMem.setObject(img, forKey: key as NSString, cost: Self.imageCost(img))
        if persistToVault {
            LocalMediaVault.shared.storePersistentThumb(data: data, for: key)
        }
        return img
    }

    /// Replace the L1 RAM thumbnail entry (e.g., after upgrading a low-res thumb to HD).
    func cacheDecodedThumbnail(_ img: UIImage, for key: String) {
        thumbMem.setObject(img, forKey: key as NSString, cost: Self.imageCost(img))
    }

    // MARK: - Preview Cache

    private func previewHEICURL(for key: String) -> URL {
        previewsDir.appendingPathComponent("\(Self.safeName(key)).heic")
    }

    private func previewJPGURL(for key: String) -> URL {
        previewsDir.appendingPathComponent("\(Self.safeName(key)).jpg")
    }

    func memoryPreview(for key: String) -> UIImage? {
        previewMem.object(forKey: key as NSString)
    }

    func preview(for key: String) -> UIImage? {
        if let img = previewMem.object(forKey: key as NSString) { return img }
        let fm = FileManager.default
        let heicURL = previewHEICURL(for: key)
        let jpgURL = previewJPGURL(for: key)
        let url: URL
        if fm.fileExists(atPath: heicURL.path) {
            url = heicURL
        } else if fm.fileExists(atPath: jpgURL.path) {
            url = jpgURL
        } else {
            return nil
        }
        guard let img = LocalMediaVault.decodeImage(fromFile: url, maxPixel: Self.hdMaxPixelSize, preferHDR: true) else { return nil }
        previewMem.setObject(img, forKey: key as NSString, cost: Self.imageCost(img))
        touchModificationDate(url)
        return img
    }

    func previewDataURL(for key: String) -> URL? {
        let fm = FileManager.default
        let heicURL = previewHEICURL(for: key)
        if fm.fileExists(atPath: heicURL.path) { return heicURL }
        let jpgURL = previewJPGURL(for: key)
        if fm.fileExists(atPath: jpgURL.path) { return jpgURL }
        return nil
    }

    @discardableResult
    func storePreview(data: Data, for key: String) -> UIImage? {
        guard let img = Self.decodeImage(from: data, maxPixel: 1800) else { return nil }
        previewMem.setObject(img, forKey: key as NSString, cost: Self.imageCost(img))
        let url = previewJPGURL(for: key)
        ioQueue.async { [weak self] in
            try? data.write(to: url, options: .atomic)
            self?.maybeTrimDiskCache()
        }
        return img
    }

    func storePreviewRawDataOnly(_ data: Data, decodedImage: UIImage?, for key: String) {
        if let img = decodedImage {
            previewMem.setObject(img, forKey: key as NSString, cost: Self.imageCost(img))
        }
        let url = previewJPGURL(for: key)
        ioQueue.async { [weak self] in
            try? data.write(to: url, options: .atomic)
            self?.maybeTrimDiskCache()
        }
    }

    func storePreviewEncoded(_ data: Data, isHEIC: Bool, decodedImage: UIImage?, for key: String) {
        if let img = decodedImage {
            previewMem.setObject(img, forKey: key as NSString, cost: Self.imageCost(img))
        }
        let targetURL = isHEIC ? previewHEICURL(for: key) : previewJPGURL(for: key)
        let altURL = isHEIC ? previewJPGURL(for: key) : previewHEICURL(for: key)
        ioQueue.async { [weak self] in
            try? data.write(to: targetURL, options: .atomic)
            try? FileManager.default.removeItem(at: altURL)
            self?.maybeTrimDiskCache()
        }
    }

    // MARK: - Metadata Cache

    func metadata(for key: String) -> PhotoExifMetadata? {
        if let b = metaMem.object(forKey: key as NSString) { return b.value }
        let url = metaDir.appendingPathComponent("\(Self.safeName(key)).json")
        guard let data = try? Data(contentsOf: url),
              let m = try? JSONDecoder().decode(PhotoExifMetadata.self, from: data) else { return nil }
        metaMem.setObject(BoxedExif(m), forKey: key as NSString)
        return m
    }

    func storeMetadata(_ meta: PhotoExifMetadata, for key: String) {
        metaMem.setObject(BoxedExif(meta), forKey: key as NSString)
        let url = metaDir.appendingPathComponent("\(Self.safeName(key)).json")
        ioQueue.async {
            if let data = try? JSONEncoder().encode(meta) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    // MARK: - Disk Usage & Eviction

    func diskUsageBytes() -> Int64 {
        var total: Int64 = 0
        for dir in [thumbsDir, previewsDir, metaDir] {
            guard let urls = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for u in urls {
                if let sz = try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    total += Int64(sz)
                }
            }
        }
        return total
    }

    func clearAll(completion: (() -> Void)? = nil) {
        clearEphemeralCache(completion: completion)
    }

    /// Clears ONLY ephemeral preview caches (Library/Caches) and RAM caches.
    /// NEVER touches persistent thumbnails, Favorites, Collections, or App Vault originals!
    func clearEphemeralCache(completion: (() -> Void)? = nil) {
        thumbMem.removeAllObjects()
        previewMem.removeAllObjects()
        metaMem.removeAllObjects()
        fullJpegLRU.removeAll()
        let dirs = [previewsDir, thumbsDir, metaDir]
        ioQueue.async {
            for dir in dirs {
                try? FileManager.default.removeItem(at: dir)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            if let completion {
                DispatchQueue.main.async(execute: completion)
            }
        }
    }

    func removePreview(for key: String) {
        previewMem.removeObject(forKey: key as NSString)
        fullJpegLRU.remove(for: key)
        let heicURL = previewHEICURL(for: key)
        let jpgURL = previewJPGURL(for: key)
        ioQueue.async {
            try? FileManager.default.removeItem(at: heicURL)
            try? FileManager.default.removeItem(at: jpgURL)
        }
    }

    func removeThumbnail(for key: String) {
        thumbMem.removeObject(forKey: key as NSString)
        let legacyURL = thumbsDir.appendingPathComponent("\(Self.safeName(key)).jpg")
        ioQueue.async {
            try? FileManager.default.removeItem(at: legacyURL)
        }
    }

    func removeMetadata(for key: String) {
        metaMem.removeObject(forKey: key as NSString)
        let url = metaDir.appendingPathComponent("\(Self.safeName(key)).json")
        ioQueue.async {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func maybeTrimDiskCache() {
        previewWritesSinceTrim += 1
        guard previewWritesSinceTrim >= 10 else { return }
        previewWritesSinceTrim = 0
        trimDiskCacheIfNeeded()
    }

    private func trimDiskCacheIfNeeded() {
        let current = diskUsageBytes()
        guard current > maxDiskBytes else { return }
        let target = Int64(Double(maxDiskBytes) * 0.75)
        var entries: [(url: URL, size: Int64, date: Date)] = []
        // Strictly trim ONLY ephemeral previewsDir (persistent thumbs live in LocalMediaVault!)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: previewsDir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for u in urls {
            if let rv = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) {
                entries.append((u, Int64(rv.fileSize ?? 0), rv.contentModificationDate ?? .distantPast))
            }
        }
        entries.sort { $0.date < $1.date }
        var remaining = current
        for e in entries {
            guard remaining > target else { break }
            try? FileManager.default.removeItem(at: e.url)
            remaining -= e.size
        }
    }

    private func touchModificationDate(_ url: URL) {
        ioQueue.async {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        }
    }

    // MARK: - ImageIO Decoding, HDR Gain Map Detection, HEIC 1620×1080 Encoding & EXIF/GPS Enrichment

    /// Returns true if the image source carries an ISO/TS 21496-1 (hdrgm / iOS 18+)
    /// or Apple HDR Gain Map auxiliary image.
    static func hasHDRGainMap(in src: CGImageSource) -> Bool {
        if #available(iOS 18.0, *) {
            if CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil {
                return true
            }
        }
        if CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil {
            return true
        }
        return false
    }

    static func hasHDRGainMap(in data: Data) -> Bool {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return hasHDRGainMap(in: src)
    }

    /// Downscale once with EXIF orientation baked upright and encode to HEIC (falling back to JPEG).
    /// On iOS 18+, HDR Gain Map sources (e.g. `hdrgm.s5p` ISO/TS 21496-1 JPEGs) are expanded via
    /// `CIImage(.expandToHDR)` + `CIContext.createCGImage(.RGBAh, extendedLinearDisplayP3)` and
    /// encoded with `.hdrImage` (HEIC first, ISO Gain Map JPEG fallback if HEIF drops the map).
    /// Do NOT copy raw EXIF orientation tags into the destination to avoid double-rotation.
    static func encodeHDImage(
        from data: Data,
        maxPixel: Int = hdMaxPixelSize,
        heicQuality: CGFloat = hdHEICQuality
    ) -> (data: Data, isHEIC: Bool, decodedImage: UIImage)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let isGM = hasHDRGainMap(in: src)
        if #available(iOS 18.0, *), isGM {
            if let sdrCI = CIImage(data: data, options: [.applyOrientationProperty: true]),
               let hdrCI = CIImage(data: data, options: [.applyOrientationProperty: true, .expandToHDR: true]),
               let result = encodeHDRGainMapPreview(
                   sdrCI: sdrCI,
                   hdrCI: hdrCI,
                   maxPixel: maxPixel,
                   heicQuality: heicQuality
               ) {
                return result
            }
        }
        guard let fallback = encodeHDImage(fromSource: src, maxPixel: maxPixel, heicQuality: heicQuality) else {
            return nil
        }
        if isGM, #available(iOS 17.0, *), let liveHDR = decodeHDRImage(data: data, maxPixel: maxPixel), liveHDR.isHighDynamicRange {
            return (fallback.data, fallback.isHEIC, liveHDR)
        }
        return fallback
    }

    static func encodeHDImage(
        fromFile url: URL,
        maxPixel: Int = hdMaxPixelSize,
        heicQuality: CGFloat = hdHEICQuality
    ) -> (data: Data, isHEIC: Bool, decodedImage: UIImage)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let isGM = hasHDRGainMap(in: src)
        if #available(iOS 18.0, *), isGM {
            if let sdrCI = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]),
               let hdrCI = CIImage(contentsOf: url, options: [.applyOrientationProperty: true, .expandToHDR: true]),
               let result = encodeHDRGainMapPreview(
                   sdrCI: sdrCI,
                   hdrCI: hdrCI,
                   maxPixel: maxPixel,
                   heicQuality: heicQuality
               ) {
                return result
            }
        }
        guard let fallback = encodeHDImage(fromSource: src, maxPixel: maxPixel, heicQuality: heicQuality) else {
            return nil
        }
        if isGM, #available(iOS 17.0, *), let liveHDR = decodeHDRImage(url: url, maxPixel: maxPixel), liveHDR.isHighDynamicRange {
            return (fallback.data, fallback.isHEIC, liveHDR)
        }
        return fallback
    }

    @available(iOS 18.0, *)
    static func encodeHDRGainMapPreview(
        sdrCI: CIImage,
        hdrCI: CIImage,
        maxPixel: Int,
        heicQuality: CGFloat
    ) -> (data: Data, isHEIC: Bool, decodedImage: UIImage)? {
        guard hdrCI.contentHeadroom > 1.0 else { return nil }
        return autoreleasepool {
            let maxDim = max(sdrCI.extent.width, sdrCI.extent.height)
            guard maxDim > 0, !sdrCI.extent.isInfinite else { return nil }
            let scale = min(1.0, CGFloat(maxPixel) / maxDim)
            let scaledSDR = scale < 0.999 ? sdrCI.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : sdrCI
            let scaledHDR = scale < 0.999 ? hdrCI.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : hdrCI
            let sdrCS = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
            let qualityKey = CIImageRepresentationOption(
                rawValue: kCGImageDestinationLossyCompressionQuality as String
            )
            let encodeOpts: [CIImageRepresentationOption: Any] = [
                qualityKey: heicQuality,
                .hdrImage: scaledHDR
            ]
            if let isoHeic = hdrCIContext.heifRepresentation(
                of: scaledSDR,
                format: .RGBA8,
                colorSpace: sdrCS,
                options: encodeOpts
            ), !isoHeic.isEmpty, hasHDRGainMap(in: isoHeic) {
                if let decodedUI = decodeHDRImage(data: isoHeic, maxPixel: maxPixel)
                    ?? renderExpandedHDRImage(scaledHDR, maxPixel: maxPixel) {
                    return (isoHeic, true, decodedUI)
                }
            }
            if let isoJpeg = hdrCIContext.jpegRepresentation(
                of: scaledSDR,
                colorSpace: sdrCS,
                options: encodeOpts
            ), !isoJpeg.isEmpty, hasHDRGainMap(in: isoJpeg) {
                if let decodedUI = decodeHDRImage(data: isoJpeg, maxPixel: maxPixel)
                    ?? renderExpandedHDRImage(scaledHDR, maxPixel: maxPixel) {
                    return (isoJpeg, false, decodedUI)
                }
            }
            return nil
        }
    }

    private static func clampedMaxPixel(for src: CGImageSource, requested: Int) -> Int {
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              max(w, h) > 0 else {
            return requested
        }
        return min(requested, max(w, h))
    }

    @available(iOS 17.0, *)
    private static func makeHDRReaderConfiguration(src: CGImageSource?, maxPixel: Int) -> UIImageReader.Configuration {
        var cfg = UIImageReader.Configuration()
        cfg.prefersHighDynamicRange = true
        cfg.preparesImagesForDisplay = false
        if let src,
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let w = props[kCGImagePropertyPixelWidth] as? Int,
           let h = props[kCGImagePropertyPixelHeight] as? Int,
           max(w, h) > maxPixel {
            cfg.preferredThumbnailSize = CGSize(width: maxPixel, height: maxPixel)
        } else {
            cfg.preferredThumbnailSize = .zero
        }
        return cfg
    }

    @available(iOS 17.0, *)
    private static func renderExpandedHDRImage(_ hdrCI: CIImage, maxPixel: Int) -> UIImage? {
        let maxDim = max(hdrCI.extent.width, hdrCI.extent.height)
        guard maxDim > 0, !hdrCI.extent.isInfinite else { return nil }
        let scale = min(1.0, CGFloat(maxPixel) / maxDim)
        let scaled = scale < 0.999 ? hdrCI.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : hdrCI
        guard let extCS = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3),
              let cg = hdrCIContext.createCGImage(
                  scaled,
                  from: scaled.extent.integral,
                  format: .RGBAh,
                  colorSpace: extCS
              ) else {
            return nil
        }
        return UIImage(cgImage: cg)
    }

    @available(iOS 17.0, *)
    static func decodeHDRImage(data: Data, maxPixel: Int) -> UIImage? {
        autoreleasepool {
            guard let src = CGImageSourceCreateWithData(data as CFData, nil),
                  hasHDRGainMap(in: src) else {
                return nil
            }
            let readerImg = UIImageReader(configuration: makeHDRReaderConfiguration(src: src, maxPixel: maxPixel))
                .image(data: data)
            if let readerImg, readerImg.isHighDynamicRange {
                return readerImg
            }
            if let hdrCI = CIImage(data: data, options: [.applyOrientationProperty: true, .expandToHDR: true]),
               let expanded = renderExpandedHDRImage(hdrCI, maxPixel: maxPixel) {
                return expanded
            }
            return readerImg
        }
    }

    @available(iOS 17.0, *)
    static func decodeHDRImage(url: URL, maxPixel: Int) -> UIImage? {
        autoreleasepool {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  hasHDRGainMap(in: src) else {
                return nil
            }
            let readerImg = UIImageReader(configuration: makeHDRReaderConfiguration(src: src, maxPixel: maxPixel))
                .image(contentsOf: url)
            if let readerImg, readerImg.isHighDynamicRange {
                return readerImg
            }
            if let hdrCI = CIImage(contentsOf: url, options: [.applyOrientationProperty: true, .expandToHDR: true]),
               let expanded = renderExpandedHDRImage(hdrCI, maxPixel: maxPixel) {
                return expanded
            }
            return readerImg
        }
    }

    private static func encodeHDImage(
        fromSource src: CGImageSource,
        maxPixel: Int,
        heicQuality: CGFloat
    ) -> (data: Data, isHEIC: Bool, decodedImage: UIImage)? {
        autoreleasepool {
            let effMaxPixel = clampedMaxPixel(for: src, requested: maxPixel)
            let decodeOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: effMaxPixel
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, decodeOpts as CFDictionary) else {
                return nil
            }

            let decodedUI = UIImage(cgImage: cg)

            let heicData = NSMutableData()
            let heicProps: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: heicQuality
            ]
            if let dest = CGImageDestinationCreateWithData(
                heicData,
                UTType.heic.identifier as CFString,
                1,
                nil
            ) {
                CGImageDestinationAddImage(dest, cg, heicProps as CFDictionary)
                if CGImageDestinationFinalize(dest), heicData.length > 0 {
                    return (heicData as Data, true, decodedUI)
                }
            }

            let jpgData = NSMutableData()
            let jpgProps: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: hdJPEGQuality
            ]
            if let dest = CGImageDestinationCreateWithData(
                jpgData,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            ) {
                CGImageDestinationAddImage(dest, cg, jpgProps as CFDictionary)
                if CGImageDestinationFinalize(dest), jpgData.length > 0 {
                    return (jpgData as Data, false, decodedUI)
                }
            }

            return nil
        }
    }

    static func decodeImage(from data: Data, maxPixel: Int, preferHDR: Bool = false) -> UIImage? {
        autoreleasepool {
            if preferHDR, #available(iOS 17.0, *) {
                if let hdr = decodeHDRImage(data: data, maxPixel: maxPixel) {
                    return hdr
                }
            }
            guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            return decodeImage(fromSource: src, maxPixel: maxPixel, preferHDR: false)
        }
    }

    static func decodeImage(fromSource src: CGImageSource, maxPixel: Int, preferHDR: Bool = false) -> UIImage? {
        autoreleasepool {
            let effMaxPixel = clampedMaxPixel(for: src, requested: maxPixel)
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: effMaxPixel
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                return UIImage(cgImage: cg)
            }
            return nil
        }
    }

    /// Extract full EXIF + GPS metadata directly from downloaded JPEG bytes via iOS `ImageIO`.
    static func extractExifFromImageData(_ data: Data, objID: UInt32) -> PhotoExifMetadata? {
        autoreleasepool {
            guard let src = CGImageSourceCreateWithData(data as CFData, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
                return nil
            }

            let width = props[kCGImagePropertyPixelWidth] as? Int
            let height = props[kCGImagePropertyPixelHeight] as? Int
            let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1

            let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
            let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
            let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any]

            var expNum: UInt32? = nil
            var expDen: UInt32? = nil
            if let expTime = exif?[kCGImagePropertyExifExposureTime] as? Double, expTime > 0 {
                if expTime >= 1.0 {
                    expNum = UInt32((expTime * 10.0).rounded())
                    expDen = 10
                } else {
                    expNum = 1
                    expDen = UInt32(max(1.0, (1.0 / expTime).rounded()))
                }
            }

            let fNum = exif?[kCGImagePropertyExifFNumber] as? Double
            let isoArr = exif?[kCGImagePropertyExifISOSpeedRatings] as? [Int]
            let iso = isoArr?.first
            let focal = exif?[kCGImagePropertyExifFocalLength] as? Double
            let focal35 = exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? Int
            let evBias = exif?[kCGImagePropertyExifExposureBiasValue] as? Double
            let metering = exif?[kCGImagePropertyExifMeteringMode] as? Int
            let wb = exif?[kCGImagePropertyExifWhiteBalance] as? Int
            let prog = exif?[kCGImagePropertyExifExposureProgram] as? Int
            let flash = exif?[kCGImagePropertyExifFlash] as? Int
            let cs = exif?[kCGImagePropertyExifColorSpace] as? Int
            let dateTaken = (exif?[kCGImagePropertyExifDateTimeOriginal] as? String)
                ?? (tiff?[kCGImagePropertyTIFFDateTime] as? String)
            let offsetTime = exif?[kCGImagePropertyExifOffsetTimeOriginal] as? String
            let model = tiff?[kCGImagePropertyTIFFModel] as? String
            let lens = exif?[kCGImagePropertyExifLensModel] as? String

            var coord: CLLocationCoordinate2D? = nil
            var altM: Double? = nil
            if let gps {
                if let lat = gps[kCGImagePropertyGPSLatitude] as? Double,
                   let lon = gps[kCGImagePropertyGPSLongitude] as? Double {
                    let latRef = (gps[kCGImagePropertyGPSLatitudeRef] as? String) ?? "N"
                    let lonRef = (gps[kCGImagePropertyGPSLongitudeRef] as? String) ?? "E"
                    let sLat = latRef.uppercased() == "S" ? -abs(lat) : abs(lat)
                    let sLon = lonRef.uppercased() == "W" ? -abs(lon) : abs(lon)
                    if !(sLat == 0 && sLon == 0) {
                        coord = CLLocationCoordinate2D(latitude: sLat, longitude: sLon)
                    }
                }
                if let alt = gps[kCGImagePropertyGPSAltitude] as? Double {
                    let altRef = (gps[kCGImagePropertyGPSAltitudeRef] as? Int) ?? 0
                    altM = altRef == 1 ? -abs(alt) : abs(alt)
                }
            }

            return PhotoExifMetadata(
                objID: objID,
                width: width,
                height: height,
                orientation: orientation,
                exposureNum: expNum,
                exposureDen: expDen,
                fNumber: fNum,
                iso: iso,
                focalLengthMM: focal,
                focalLength35MM: focal35,
                evBias: evBias,
                meteringMode: metering,
                whiteBalance: wb,
                exposureProgram: prog,
                flash: flash,
                colorSpace: cs,
                dateTaken: dateTaken,
                offsetTime: offsetTime,
                cameraModel: model,
                lensModel: lens,
                coordinate: coord,
                altitudeMeters: altM,
                hasEmbeddedPreview: false
            )
        }
    }

    private static func safeName(_ key: String) -> String {
        key.map { ch in
            (ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-")) ? ch : "_"
        }.reduce(into: "") { $0.append($1) }
    }

    private static func imageCost(_ img: UIImage) -> Int {
        guard let cg = img.cgImage else { return 64 * 1024 }
        return cg.bytesPerRow * cg.height
    }
}
