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

/// Memory-bounded caching system for Luminol Gallery (iOS 18+):
///   - L1 RAM (`NSCache`): 24 MB thumbs + 40 MB previews + auto purge on memory warning
///   - L1.5 RAM (`InMemoryDataLRU`): Strict 100 MiB memory-only LRU of full received JPG bytes
///   - L2 Ephemeral Disk (`Caches/LuminolGallery/previews/`): 512 MB LRU of `.heic` previews
final class GalleryImageCache: @unchecked Sendable {
    static let shared = GalleryImageCache()

    /// Longest-edge cap producing exact 1620×1080 (landscape) / 1080×1620 (portrait) for 3:2 DC-S5 frames.
    static let hdMaxPixelSize: Int = 1620
    static let hdHEICQuality: CGFloat = 0.78
    /// Strict RAM-only cap for keeping received original JPG bytes after HEIC preview encoding.
    static let maxInMemoryJPEGBytes: Int = 100 * 1024 * 1024

    private static let hdrCIContext = CIContext(options: [.cacheIntermediates: false])

    private let thumbMem = NSCache<NSString, UIImage>()
    private let previewMem = NSCache<NSString, UIImage>()
    private let fullJpegLRU = InMemoryDataLRU(maxBytes: GalleryImageCache.maxInMemoryJPEGBytes)

    private let ioQueue = DispatchQueue(label: "com.lumimod.luminol.gallery.cache", qos: .utility)
    private let rootURL: URL
    private let previewsDir: URL
    private let maxDiskBytes: Int64 = 512 * 1024 * 1024 // 512 MB
    private var previewWritesSinceTrim: Int = 0
    private var memWarnObserver: NSObjectProtocol?

    init(rootURL: URL? = nil) {
        thumbMem.totalCostLimit = 24 * 1024 * 1024
        thumbMem.countLimit = 260
        previewMem.totalCostLimit = 40 * 1024 * 1024
        previewMem.countLimit = 5

        if let rootURL {
            self.rootURL = rootURL
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            self.rootURL = caches.appendingPathComponent("LuminolGallery", isDirectory: true)
        }
        self.previewsDir = self.rootURL.appendingPathComponent("previews", isDirectory: true)
        try? FileManager.default.createDirectory(at: previewsDir, withIntermediateDirectories: true)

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

    var inMemoryJPEGBytes: Int { fullJpegLRU.totalBytes }

    @discardableResult
    func storeInMemoryJPEG(_ data: Data, for key: String) -> Bool {
        fullJpegLRU.insert(data, for: key)
    }

    func inMemoryJPEG(for key: String) -> Data? { fullJpegLRU.data(for: key) }
    func hasInMemoryJPEG(for key: String) -> Bool { fullJpegLRU.contains(key) }
    func touchInMemoryJPEG(for key: String) { fullJpegLRU.touch(key) }

    // MARK: - Thumbnail Cache

    func memoryThumbnail(for key: String) -> UIImage? {
        thumbMem.object(forKey: key as NSString)
    }

    func thumbnail(for key: String) -> UIImage? {
        if let img = thumbMem.object(forKey: key as NSString) { return img }
        guard let img = LocalMediaVault.shared.loadPersistentThumb(for: key, maxPixel: 360) else { return nil }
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

    func cacheDecodedThumbnail(_ img: UIImage, for key: String) {
        thumbMem.setObject(img, forKey: key as NSString, cost: Self.imageCost(img))
    }

    // MARK: - Preview Cache (.heic only)

    private func previewURL(for key: String) -> URL {
        previewsDir.appendingPathComponent("\(Self.safeName(key)).heic")
    }

    func memoryPreview(for key: String) -> UIImage? {
        previewMem.object(forKey: key as NSString)
    }

    func preview(for key: String) -> UIImage? {
        if let img = previewMem.object(forKey: key as NSString) { return img }
        let url = previewURL(for: key)
        guard FileManager.default.fileExists(atPath: url.path),
              let img = LocalMediaVault.decodeImage(fromFile: url, maxPixel: Self.hdMaxPixelSize, preferHDR: true) else {
            return nil
        }
        previewMem.setObject(img, forKey: key as NSString, cost: Self.imageCost(img))
        touchModificationDate(url)
        return img
    }

    func previewDataURL(for key: String) -> URL? {
        let url = previewURL(for: key)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func storePreviewEncoded(_ data: Data, decodedImage: UIImage?, for key: String) {
        if let img = decodedImage {
            previewMem.setObject(img, forKey: key as NSString, cost: Self.imageCost(img))
        }
        let targetURL = previewURL(for: key)
        ioQueue.async { [weak self] in
            try? data.write(to: targetURL, options: .atomic)
            self?.maybeTrimDiskCache()
        }
    }

    // MARK: - Disk Usage & Eviction

    func diskUsageBytes() -> Int64 {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: previewsDir,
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

    /// Clears ONLY ephemeral preview caches (Library/Caches) and RAM caches.
    /// NEVER touches persistent thumbnails, Favorites, Collections, or App Vault originals!
    func clearEphemeralCache(completion: (() -> Void)? = nil) {
        thumbMem.removeAllObjects()
        previewMem.removeAllObjects()
        fullJpegLRU.removeAll()
        let dir = previewsDir
        ioQueue.async {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let completion {
                DispatchQueue.main.async(execute: completion)
            }
        }
    }

    func removePreview(for key: String) {
        previewMem.removeObject(forKey: key as NSString)
        fullJpegLRU.remove(for: key)
        let url = previewURL(for: key)
        ioQueue.async {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func removeThumbnail(for key: String) {
        thumbMem.removeObject(forKey: key as NSString)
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

    // MARK: - ImageIO Decoding, HDR Gain Map & HEIC 1620×1080 Encoding

    private enum ImageInput {
        case data(Data)
        case file(URL)

        func makeSource() -> CGImageSource? {
            switch self {
            case .data(let d): return CGImageSourceCreateWithData(d as CFData, nil)
            case .file(let u): return CGImageSourceCreateWithURL(u as CFURL, nil)
            }
        }

        func makeCIImage(options: [CIImageOption: Any]) -> CIImage? {
            switch self {
            case .data(let d): return CIImage(data: d, options: options)
            case .file(let u): return CIImage(contentsOf: u, options: options)
            }
        }

        func readWith(_ reader: UIImageReader) -> UIImage? {
            switch self {
            case .data(let d): return reader.image(data: d)
            case .file(let u): return reader.image(contentsOf: u)
            }
        }
    }

    static func hasHDRGainMap(in src: CGImageSource) -> Bool {
        CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil
            || CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil
    }

    static func hasHDRGainMap(in data: Data) -> Bool {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return hasHDRGainMap(in: src)
    }

    static func encodeHDImage(
        from data: Data,
        maxPixel: Int = hdMaxPixelSize,
        heicQuality: CGFloat = hdHEICQuality
    ) -> (data: Data, decodedImage: UIImage)? {
        encodeHDImage(input: .data(data), maxPixel: maxPixel, heicQuality: heicQuality)
    }

    static func encodeHDImage(
        fromFile url: URL,
        maxPixel: Int = hdMaxPixelSize,
        heicQuality: CGFloat = hdHEICQuality
    ) -> (data: Data, decodedImage: UIImage)? {
        encodeHDImage(input: .file(url), maxPixel: maxPixel, heicQuality: heicQuality)
    }

    private static func encodeHDImage(
        input: ImageInput,
        maxPixel: Int,
        heicQuality: CGFloat
    ) -> (data: Data, decodedImage: UIImage)? {
        guard let src = input.makeSource() else { return nil }
        let isGM = hasHDRGainMap(in: src)
        if isGM,
           let sdrCI = input.makeCIImage(options: [.applyOrientationProperty: true]),
           let hdrCI = input.makeCIImage(options: [.applyOrientationProperty: true, .expandToHDR: true]),
           let result = encodeHDRGainMapPreview(
               sdrCI: sdrCI,
               hdrCI: hdrCI,
               maxPixel: maxPixel,
               heicQuality: heicQuality
           ) {
            return result
        }
        guard let fallback = encodeHDImage(fromSource: src, maxPixel: maxPixel, heicQuality: heicQuality) else {
            return nil
        }
        if isGM, let liveHDR = decodeHDRImage(input: input, maxPixel: maxPixel), liveHDR.isHighDynamicRange {
            return (fallback.data, liveHDR)
        }
        return fallback
    }

    static func encodeHDRGainMapPreview(
        sdrCI: CIImage,
        hdrCI: CIImage,
        maxPixel: Int,
        heicQuality: CGFloat
    ) -> (data: Data, decodedImage: UIImage)? {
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
                format: .RGBX8,
                colorSpace: sdrCS,
                options: encodeOpts
            ), !isoHeic.isEmpty, hasHDRGainMap(in: isoHeic) {
                if let decodedUI = decodeHDRImage(data: isoHeic, maxPixel: maxPixel)
                    ?? renderExpandedHDRImage(scaledHDR, maxPixel: maxPixel) {
                    return (isoHeic, decodedUI)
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

    static func decodeHDRImage(data: Data, maxPixel: Int) -> UIImage? {
        decodeHDRImage(input: .data(data), maxPixel: maxPixel)
    }

    static func decodeHDRImage(url: URL, maxPixel: Int) -> UIImage? {
        decodeHDRImage(input: .file(url), maxPixel: maxPixel)
    }

    private static func decodeHDRImage(input: ImageInput, maxPixel: Int) -> UIImage? {
        autoreleasepool {
            guard let src = input.makeSource(), hasHDRGainMap(in: src) else { return nil }
            let readerImg = input.readWith(UIImageReader(configuration: makeHDRReaderConfiguration(src: src, maxPixel: maxPixel)))
            if let readerImg, readerImg.isHighDynamicRange {
                return readerImg
            }
            if let hdrCI = input.makeCIImage(options: [.applyOrientationProperty: true, .expandToHDR: true]),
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
    ) -> (data: Data, decodedImage: UIImage)? {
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
            let heicData = NSMutableData()
            let heicProps: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: heicQuality
            ]
            guard let dest = CGImageDestinationCreateWithData(
                heicData,
                UTType.heic.identifier as CFString,
                1,
                nil
            ) else {
                return nil
            }
            CGImageDestinationAddImage(dest, cg, heicProps as CFDictionary)
            guard CGImageDestinationFinalize(dest), heicData.length > 0 else {
                return nil
            }
            return (heicData as Data, UIImage(cgImage: cg))
        }
    }

    static func decodeImage(from data: Data, maxPixel: Int, preferHDR: Bool = false) -> UIImage? {
        autoreleasepool {
            if preferHDR, let hdr = decodeHDRImage(data: data, maxPixel: maxPixel) {
                return hdr
            }
            guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            return decodeImage(fromSource: src, maxPixel: maxPixel)
        }
    }

    static func decodeImage(fromSource src: CGImageSource, maxPixel: Int) -> UIImage? {
        autoreleasepool {
            let effMaxPixel = clampedMaxPixel(for: src, requested: maxPixel)
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: effMaxPixel
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
            return UIImage(cgImage: cg)
        }
    }

    /// Extract full EXIF + GPS metadata directly from downloaded JPEG bytes via iOS `ImageIO`.
    static func extractExifFromImageData(_ data: Data, objID: UInt32) -> PhotoExifMetadata? {
        autoreleasepool {
            guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            return extractExif(fromSource: src, objID: objID)
        }
    }

    /// Extract full EXIF + GPS metadata directly from a local file URL (header-only, no pixel decode).
    static func extractExif(fromFileURL url: URL, objID: UInt32) -> PhotoExifMetadata? {
        autoreleasepool {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return extractExif(fromSource: src, objID: objID)
        }
    }

    private static func extractExif(fromSource src: CGImageSource, objID: UInt32) -> PhotoExifMetadata? {
        autoreleasepool {
            guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
                return nil
            }

            let width = props[kCGImagePropertyPixelWidth] as? Int
            let height = props[kCGImagePropertyPixelHeight] as? Int
            let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1

            let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
            let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
            let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any]
            let software = (tiff?[kCGImagePropertyTIFFSoftware] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let imageDesc = (tiff?[kCGImagePropertyTIFFImageDescription] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)

            var expNum: UInt32? = nil
            var expDen: UInt32? = nil
            if let expTime = exif?[kCGImagePropertyExifExposureTime] as? Double, expTime.isFinite, expTime > 0 {
                if expTime >= 1.0 {
                    let scaled = (expTime * 10.0).rounded()
                    expNum = UInt32(min(Double(UInt32.max), max(1.0, scaled)))
                    expDen = 10
                } else {
                    expNum = 1
                    let inv = (1.0 / expTime).rounded()
                    expDen = UInt32(min(Double(UInt32.max), max(1.0, inv)))
                }
            }

            var coord: CLLocationCoordinate2D? = nil
            var altM: Double? = nil
            if let gps {
                if let lat = gps[kCGImagePropertyGPSLatitude] as? Double,
                   let lon = gps[kCGImagePropertyGPSLongitude] as? Double,
                   lat.isFinite, lon.isFinite {
                    let latRef = (gps[kCGImagePropertyGPSLatitudeRef] as? String) ?? "N"
                    let lonRef = (gps[kCGImagePropertyGPSLongitudeRef] as? String) ?? "E"
                    let sLat = latRef.uppercased() == "S" ? -abs(lat) : abs(lat)
                    let sLon = lonRef.uppercased() == "W" ? -abs(lon) : abs(lon)
                    if abs(sLat) <= 90.0 && abs(sLon) <= 180.0 && !(sLat == 0 && sLon == 0) {
                        coord = CLLocationCoordinate2D(latitude: sLat, longitude: sLon)
                    }
                }
                if let alt = gps[kCGImagePropertyGPSAltitude] as? Double, alt.isFinite {
                    let altRef = (gps[kCGImagePropertyGPSAltitudeRef] as? Int) ?? 0
                    altM = altRef == 1 ? -abs(alt) : abs(alt)
                }
            }

            return PhotoExifMetadata(
                objID: objID,
                schemaVersion: PhotoExifMetadata.currentSchemaVersion,
                width: width,
                height: height,
                orientation: orientation,
                exposureNum: expNum,
                exposureDen: expDen,
                fNumber: exif?[kCGImagePropertyExifFNumber] as? Double,
                iso: (exif?[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first,
                focalLengthMM: exif?[kCGImagePropertyExifFocalLength] as? Double,
                focalLength35MM: exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? Int,
                evBias: exif?[kCGImagePropertyExifExposureBiasValue] as? Double,
                meteringMode: exif?[kCGImagePropertyExifMeteringMode] as? Int,
                whiteBalance: exif?[kCGImagePropertyExifWhiteBalance] as? Int,
                exposureProgram: exif?[kCGImagePropertyExifExposureProgram] as? Int,
                flash: exif?[kCGImagePropertyExifFlash] as? Int,
                colorSpace: exif?[kCGImagePropertyExifColorSpace] as? Int,
                dateTaken: (exif?[kCGImagePropertyExifDateTimeOriginal] as? String)
                    ?? (tiff?[kCGImagePropertyTIFFDateTime] as? String),
                offsetTime: exif?[kCGImagePropertyExifOffsetTimeOriginal] as? String,
                cameraModel: tiff?[kCGImagePropertyTIFFModel] as? String,
                lensModel: exif?[kCGImagePropertyExifLensModel] as? String,
                software: (software?.isEmpty == false) ? software : nil,
                imageDescription: (imageDesc?.isEmpty == false) ? imageDesc : nil,
                coordinate: coord,
                altitudeMeters: altM,
                hasEmbeddedPreview: false
            )
        }
    }

    static func safeName(_ key: String) -> String {
        key.map { ch in
            (ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-")) ? ch : "_"
        }.reduce(into: "") { $0.append($1) }
    }

    private static func imageCost(_ img: UIImage) -> Int {
        guard let cg = img.cgImage else { return 64 * 1024 }
        return cg.bytesPerRow * cg.height
    }
}
