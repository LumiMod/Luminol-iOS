import Foundation
import SwiftUI
import UIKit
import Photos

/// Main-actor state store driving the Luminol iOS Gallery tab, streaming photo viewer,
/// coalesced BUDP batch thumbnail engine, memory-bounded LRU caches, and Photos library downloads.
@MainActor
final class GalleryStore: ObservableObject {
    static let shared = GalleryStore()

    private static let kLastHost = "luminol.gallery.lastHost"
    private static let kPreferHighSpeed = "luminol.gallery.preferHighSpeed"
    private static let maxInMemoryThumbnails = 180

    // MARK: - Published State

    @Published private(set) var connectionState: GalleryConnectionState = .disconnected
    @Published private(set) var discoveredCameras: [DiscoveredGalleryCamera] = []
    @Published var manualHost: String {
        didSet { UserDefaults.standard.set(manualHost, forKey: Self.kLastHost) }
    }
    @Published var preferHighSpeed: Bool {
        didSet { UserDefaults.standard.set(preferHighSpeed, forKey: Self.kPreferHighSpeed) }
    }

    @Published var slotFilter: GallerySlotFilter = .all
    @Published private(set) var items: [CameraPhotoItem] = []
    @Published private(set) var isLoadingList = false

    // Bounded in-memory thumbnail & preview maps (never grow unbounded on 1,000+ photo cards!)
    @Published private(set) var thumbnails: [UInt32: UIImage] = [:]
    @Published private(set) var metadataByID: [UInt32: PhotoExifMetadata] = [:]
    @Published private(set) var previewImages: [UInt32: UIImage] = [:]

    // Active full-screen viewer streaming state
    @Published private(set) var streamingObjID: UInt32? = nil
    @Published private(set) var streamingProgress: Double = 0
    @Published private(set) var lastSpeedMBps: Double = 0

    // Download & save status
    @Published private(set) var downloadTask: GalleryDownloadTaskState? = nil
    @Published private(set) var savedObjIDs: Set<UInt32> = []
    @Published var bannerMessage: String? = nil
    @Published private(set) var cacheSizeBytes: Int64 = 0

    private let client = GalleryClient()
    private let cache = GalleryImageCache.shared
    private let decodeQueue = DispatchQueue(label: "com.lumimod.luminol.gallery.decode", qos: .userInitiated)

    // LRU order tracking for bounded `thumbnails` dictionary
    private var thumbLRUOrder: [UInt32] = []

    // Coalesced batch-thumbnail queue
    private var pendingThumbIDs: [UInt32] = []
    private var pendingThumbSet: Set<UInt32> = []
    private var thumbFlushTask: Task<Void, Never>?
    private var isFetchingThumbBatch = false

    // Active viewer stream & discovery loop
    private var activePreviewTask: Task<Void, Never>?
    private var activeViewerObjID: UInt32?
    private var viewerGeneration: UInt64 = 0
    private var autoDiscoveryTask: Task<Void, Never>?
    private var memWarnObserver: NSObjectProtocol?

    private init() {
        self.manualHost = UserDefaults.standard.string(forKey: Self.kLastHost) ?? GalleryProtocol.defaultAPHost
        if UserDefaults.standard.object(forKey: Self.kPreferHighSpeed) != nil {
            self.preferHighSpeed = UserDefaults.standard.bool(forKey: Self.kPreferHighSpeed)
        } else {
            self.preferHighSpeed = true
        }
        refreshCacheSize()

        memWarnObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleMemoryWarning()
            }
        }
    }

    private func handleMemoryWarning() {
        cache.purgeMemoryCaches()
        if let cur = activeViewerObjID {
            let keep = previewImages[cur]
            previewImages.removeAll(keepingCapacity: false)
            if let keep { previewImages[cur] = keep }
        } else {
            previewImages.removeAll(keepingCapacity: false)
        }
        if thumbnails.count > 48 {
            let keepIDs = Set(thumbLRUOrder.suffix(48))
            thumbnails = thumbnails.filter { keepIDs.contains($0.key) }
            thumbLRUOrder = thumbLRUOrder.filter { keepIDs.contains($0) }
        }
    }

    private func putThumbnail(_ img: UIImage, for objID: UInt32) {
        thumbnails[objID] = img
        if let existing = thumbLRUOrder.firstIndex(of: objID) {
            thumbLRUOrder.remove(at: existing)
        }
        thumbLRUOrder.append(objID)
        while thumbLRUOrder.count > Self.maxInMemoryThumbnails {
            let oldest = thumbLRUOrder.removeFirst()
            thumbnails.removeValue(forKey: oldest)
        }
    }

    private func prunePreviews(keeping keepIDs: Set<UInt32>) {
        guard previewImages.count > keepIDs.count else { return }
        for k in Array(previewImages.keys) where !keepIDs.contains(k) {
            previewImages.removeValue(forKey: k)
        }
    }

    // MARK: - Filtered Catalog

    var hasBothSlots: Bool {
        var hasSD1 = false
        var hasSD2 = false
        for it in items {
            if it.slotIndex == 0 { hasSD1 = true } else { hasSD2 = true }
            if hasSD1 && hasSD2 { return true }
        }
        return false
    }

    var filteredItems: [CameraPhotoItem] {
        switch slotFilter {
        case .all: return items
        case .sd1: return items.filter { $0.slotIndex == 0 }
        case .sd2: return items.filter { $0.slotIndex == 1 }
        }
    }

    // MARK: - Discovery & Connection

    func discoverCameras(silent: Bool = false) {
        let wasConnected = connectionState.isConnected
        if !wasConnected && !silent { connectionState = .discovering }
        let extra = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)

        Task.detached(priority: .userInitiated) {
            let found = BUDPReceiver.discoverCameras(extraHosts: extra.isEmpty ? [] : [extra], timeoutSec: 1.2)
            await MainActor.run {
                if !found.isEmpty || !silent {
                    self.discoveredCameras = found
                }
                if !self.connectionState.isConnected && self.connectionState == .discovering {
                    self.connectionState = .disconnected
                }
            }
        }
    }

    func startAutoDiscoveryLoop() {
        autoDiscoveryTask?.cancel()
        autoDiscoveryTask = Task {
            var first = true
            while !Task.isCancelled {
                if !connectionState.isConnected {
                    discoverCameras(silent: !first)
                    first = false
                }
                try? await Task.sleep(nanoseconds: 2_500_000_000)
            }
        }
    }

    func stopAutoDiscoveryLoop() {
        autoDiscoveryTask?.cancel()
        autoDiscoveryTask = nil
    }

    func connect(to host: String, port: UInt16 = GalleryProtocol.defaultTCPPort) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        manualHost = trimmed
        connectionState = .connecting(trimmed)

        Task {
            do {
                let info = try await client.connect(host: trimmed, port: port, preferHighSpeed: preferHighSpeed)
                connectionState = .connected(
                    host: trimmed,
                    model: info.model.isEmpty ? "LUMIX DC-S5" : info.model,
                    budp: info.supportsBUDP,
                    highSpeed: info.isHighSpeed
                )
                await reloadCatalog(forceRescan: false)
            } catch {
                connectionState = .failed(error.localizedDescription)
            }
        }
    }

    func disconnect() {
        activePreviewTask?.cancel()
        thumbFlushTask?.cancel()
        pendingThumbIDs.removeAll()
        pendingThumbSet.removeAll()
        activeViewerObjID = nil
        streamingObjID = nil
        previewImages.removeAll()

        Task {
            await client.disconnect()
            connectionState = .disconnected
            items = []
        }
    }

    func toggleHighSpeedMode() {
        guard case .connected(let host, let model, let budp, let curFast) = connectionState else { return }
        let target = !curFast
        preferHighSpeed = target
        Task {
            do {
                let active = try await client.setHighSpeedPerf(target)
                connectionState = .connected(host: host, model: model, budp: budp, highSpeed: active)
            } catch {
                showBanner(error.localizedDescription)
            }
        }
    }

    // MARK: - Catalog Loading

    func reloadCatalog(forceRescan: Bool) async {
        guard client.isConnected else { return }
        isLoadingList = true
        defer { isLoadingList = false }
        do {
            let fetched = try await client.listItems(slot: .all, forceRescan: forceRescan)
            self.items = fetched
            if !hasBothSlots { slotFilter = .all }
            // Warm first viewport of cached thumbs & metadata off-main
            let sample = Array(fetched.prefix(36))
            Task.detached(priority: .userInitiated) {
                var warmThumbs: [(UInt32, UIImage)] = []
                var warmMeta: [UInt32: PhotoExifMetadata] = [:]
                for it in sample {
                    if let img = GalleryImageCache.shared.thumbnail(for: it.cacheKey) {
                        warmThumbs.append((it.objID, img))
                    }
                    if let m = GalleryImageCache.shared.metadata(for: it.cacheKey) {
                        warmMeta[it.objID] = m
                    }
                }
                await MainActor.run {
                    for (oid, img) in warmThumbs where self.thumbnails[oid] == nil {
                        self.putThumbnail(img, for: oid)
                    }
                    for (k, v) in warmMeta where self.metadataByID[k] == nil {
                        self.metadataByID[k] = v
                    }
                }
            }
            refreshCacheSize()
        } catch {
            showBanner(error.localizedDescription)
        }
    }

    // MARK: - Coalesced Batch Thumbnail Loading (BUDP Burst!)

    func requestThumbnailIfNeeded(for item: CameraPhotoItem) {
        if thumbnails[item.objID] != nil { return }
        if let mem = cache.memoryThumbnail(for: item.cacheKey) {
            putThumbnail(mem, for: item.objID)
            return
        }
        let oid = item.objID
        let key = item.cacheKey
        guard !pendingThumbSet.contains(oid) else { return }
        pendingThumbSet.insert(oid)

        Task.detached(priority: .userInitiated) {
            if let disk = GalleryImageCache.shared.thumbnail(for: key) {
                await MainActor.run {
                    self.putThumbnail(disk, for: oid)
                    self.pendingThumbSet.remove(oid)
                }
                return
            }
            await MainActor.run {
                guard self.client.isConnected else {
                    self.pendingThumbSet.remove(oid)
                    return
                }
                self.pendingThumbIDs.append(oid)
                if self.thumbFlushTask == nil {
                    self.thumbFlushTask = Task {
                        try? await Task.sleep(nanoseconds: 25_000_000)
                        self.thumbFlushTask = nil
                        await self.flushPendingThumbnailBatches()
                    }
                }
            }
        }
    }

    private func flushPendingThumbnailBatches() async {
        guard !isFetchingThumbBatch, client.isConnected else { return }
        isFetchingThumbBatch = true
        defer { isFetchingThumbBatch = false }

        while !pendingThumbIDs.isEmpty && client.isConnected {
            // Completely yield the link while full-screen viewer or download is active!
            if activeViewerObjID != nil || streamingObjID != nil || downloadTask != nil {
                try? await Task.sleep(nanoseconds: 150_000_000)
                continue
            }
            let batchCount = min(GalleryProtocol.thumbBatchMax, pendingThumbIDs.count)
            let batchIDs = Array(pendingThumbIDs.prefix(batchCount))
            pendingThumbIDs.removeFirst(batchCount)
            for id in batchIDs { pendingThumbSet.remove(id) }

            let itemMap = Dictionary(uniqueKeysWithValues: items.map { ($0.objID, $0) })
            do {
                let (decoded, speed) = try await client.fetchThumbBatch(objIDs: batchIDs)
                if speed > 0 { lastSpeedMBps = speed }
                for (oid, jpegData) in decoded {
                    guard let it = itemMap[oid] else { continue }
                    if let img = cache.storeThumbnail(data: jpegData, for: it.cacheKey) {
                        putThumbnail(img, for: oid)
                    }
                }
                refreshCacheSize()
            } catch {
                // Re-queue failed IDs if viewer preempted the batch
                if activeViewerObjID != nil {
                    for id in batchIDs where thumbnails[id] == nil && !pendingThumbSet.contains(id) {
                        pendingThumbSet.insert(id)
                        pendingThumbIDs.append(id)
                    }
                }
                break
            }
        }
    }

    // MARK: - Ordered Viewer Pipeline: (1) EXIF+GPS -> (2) Streaming Crisp Preview -> (3) Next Prefetch

    func openViewerItem(_ item: CameraPhotoItem, in list: [CameraPhotoItem]) {
        viewerGeneration &+= 1
        let gen = viewerGeneration
        activeViewerObjID = item.objID
        activePreviewTask?.cancel()

        // Immediately preempt any running grid thumbnail batch or previous photo preview!
        if isFetchingThumbBatch || streamingObjID != nil {
            client.cancelActiveTransfer()
            streamingObjID = nil
        }

        // Strict sliding-window memory cap: keep ONLY [prev, current, next] in RAM!
        var keepIDs: Set<UInt32> = [item.objID]
        var nextItem: CameraPhotoItem? = nil
        if let idx = list.firstIndex(where: { $0.objID == item.objID }) {
            if idx > 0 { keepIDs.insert(list[idx - 1].objID) }
            if idx + 1 < list.count {
                keepIDs.insert(list[idx + 1].objID)
                nextItem = list[idx + 1]
            }
        }
        prunePreviews(keeping: keepIDs)

        activePreviewTask = Task {
            // Step 1: Sync EXIF + GPS FIRST (~25 ms over TCP) so parameters & map appear right away!
            await loadMetadataOrdered(for: item)
            guard !Task.isCancelled, viewerGeneration == gen else { return }

            // Step 2: Check L1/L2 preview cache off-main before hitting BUDP
            if previewImages[item.objID] == nil {
                let key = item.cacheKey
                let cachedImg: UIImage? = await Task.detached(priority: .userInitiated) {
                    GalleryImageCache.shared.preview(for: key)
                }.value
                guard !Task.isCancelled, viewerGeneration == gen else { return }

                if let cachedImg {
                    previewImages[item.objID] = cachedImg
                    streamingObjID = nil
                    streamingProgress = 1.0
                } else if client.isConnected {
                    streamingObjID = item.objID
                    streamingProgress = 0.02
                    await streamPreviewInternal(for: item, generation: gen, isPrefetch: false)
                }
            }

            // Step 3: Light single-neighbor prefetch (only next photo) if user stays on this image
            guard !Task.isCancelled, viewerGeneration == gen, let nb = nextItem, client.isConnected else { return }
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled, viewerGeneration == gen, downloadTask == nil else { return }

            await loadMetadataOrdered(for: nb)
            guard !Task.isCancelled, viewerGeneration == gen else { return }

            if previewImages[nb.objID] == nil {
                let nbKey = nb.cacheKey
                let cachedNb: UIImage? = await Task.detached(priority: .utility) {
                    GalleryImageCache.shared.preview(for: nbKey)
                }.value
                guard !Task.isCancelled, viewerGeneration == gen else { return }
                if let cachedNb {
                    previewImages[nb.objID] = cachedNb
                } else {
                    await streamPreviewInternal(for: nb, generation: gen, isPrefetch: true)
                }
            }
        }
    }

    func closeViewer() {
        viewerGeneration &+= 1
        activeViewerObjID = nil
        activePreviewTask?.cancel()
        activePreviewTask = nil
        if streamingObjID != nil {
            client.cancelActiveTransfer()
            streamingObjID = nil
        }
        // Release decoded full-screen preview bitmaps immediately when closing viewer
        previewImages.removeAll(keepingCapacity: false)

        // Resume any grid thumbnail batches that were preempted while viewing full-screen
        if !pendingThumbIDs.isEmpty && client.isConnected && !isFetchingThumbBatch {
            Task {
                await self.flushPendingThumbnailBatches()
            }
        }
    }

    private func streamPreviewInternal(for item: CameraPhotoItem, generation gen: UInt64, isPrefetch: Bool) async {
        let key = item.cacheKey
        let oid = item.objID
        let decoder = StreamingImageDecoder(maxPixelSize: 1800)

        // Coalescing guard: if decodeQueue is still decoding an earlier chunk, drop intermediate frames
        final class DecodeGate {
            let lock = NSLock()
            var busy = false
            func tryEnter() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if busy { return false }
                busy = true
                return true
            }
            func leave() {
                lock.lock()
                busy = false
                lock.unlock()
            }
        }
        let decodeGate = DecodeGate()

        do {
            let (jpegData, speed) = try await client.streamAsset(
                objID: oid,
                kind: .preview,
                emitPrefixData: !isPrefetch,
                onStreamUpdate: { [weak self] prefixData, received, total, speedMBps in
                    guard let self else { return }
                    let frac = total > 0 ? min(0.99, Double(received) / Double(total)) : 0
                    Task { @MainActor in
                        if !isPrefetch && self.viewerGeneration == gen && self.activeViewerObjID == oid {
                            self.streamingProgress = frac
                            if speedMBps > 0 { self.lastSpeedMBps = speedMBps }
                        }
                    }
                    // Offload incremental JPEG decoding to background decodeQueue (NEVER block BUDP socket!)
                    if !isPrefetch, let chunkSnapshot = prefixData, decodeGate.tryEnter() {
                        self.decodeQueue.async {
                            defer { decodeGate.leave() }
                            let partialImg = decoder.update(contiguousData: chunkSnapshot, isFinal: false)
                            if let partialImg {
                                Task { @MainActor in
                                    if self.viewerGeneration == gen && self.activeViewerObjID == oid && self.streamingObjID == oid {
                                        self.previewImages[oid] = partialImg
                                    }
                                }
                            }
                        }
                    }
                }
            )

            guard viewerGeneration == gen else { return }
            if speed > 0 { lastSpeedMBps = speed }

            // Final crisp downsampled decode + EXIF/GPS enrichment off-main inside autoreleasepool
            let (finalImg, imgExif): (UIImage?, PhotoExifMetadata?) = await withCheckedContinuation { cont in
                decodeQueue.async {
                    let img = GalleryImageCache.decodeImage(from: jpegData, maxPixel: 1800)
                    let exif = GalleryImageCache.extractExifFromImageData(jpegData, objID: oid)
                    GalleryImageCache.shared.storePreviewRawDataOnly(jpegData, decodedImage: img, for: key)
                    cont.resume(returning: (img, exif))
                }
            }

            guard viewerGeneration == gen else { return }
            if let finalImg {
                previewImages[oid] = finalImg
                if thumbnails[oid] == nil { putThumbnail(finalImg, for: oid) }
            }

            if let imgExif {
                let merged = metadataByID[oid]?.merged(with: imgExif) ?? imgExif
                metadataByID[oid] = merged
                cache.storeMetadata(merged, for: key)
            }

            if !isPrefetch && activeViewerObjID == oid {
                streamingObjID = nil
                streamingProgress = 1.0
            }
            refreshCacheSize()
        } catch {
            if !isPrefetch && viewerGeneration == gen && activeViewerObjID == oid {
                streamingObjID = nil
                if case GalleryClientError.cancelled = error {
                    // Normal fast-swipe cancel
                } else if case BUDPError.cancelled = error {
                    // Normal fast-swipe cancel
                } else {
                    showBanner(error.localizedDescription)
                }
            }
        }
    }

    // MARK: - EXIF & GPS Metadata

    private func loadMetadataOrdered(for item: CameraPhotoItem) async {
        if metadataByID[item.objID] != nil { return }
        let oid = item.objID
        let key = item.cacheKey
        let cachedMeta: PhotoExifMetadata? = await Task.detached(priority: .userInitiated) {
            GalleryImageCache.shared.metadata(for: key)
        }.value
        if let cachedMeta {
            metadataByID[oid] = cachedMeta
            return
        }
        guard client.isConnected else { return }
        do {
            let meta = try await client.fetchMetadata(objID: oid)
            let merged = metadataByID[oid]?.merged(with: meta) ?? meta
            metadataByID[oid] = merged
            cache.storeMetadata(merged, for: key)
            if merged.hasGPS, let idx = items.firstIndex(where: { $0.objID == oid }) {
                items[idx].knownHasGPS = true
            }
        } catch {
            // Will still be enriched from JPEG ImageIO once preview finishes
        }
    }

    // MARK: - Full-Res Download to iOS Photos Library

    func downloadAndSave(items toDownload: [CameraPhotoItem], preferRAW: Bool, lang: AppLanguage) {
        guard client.isConnected, downloadTask == nil, !toDownload.isEmpty else { return }
        activePreviewTask?.cancel()
        if streamingObjID != nil {
            client.cancelActiveTransfer()
            streamingObjID = nil
        }

        Task {
            let auth = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard auth == .authorized || auth == .limited else {
                showBanner(lang.t("Photos access denied. Enable in iOS Settings.", "未授予相册写入权限，请在系统设置中开启。"))
                return
            }

            var savedCount = 0
            for (idx, item) in toDownload.enumerated() {
                let kind: GalleryProtocol.AssetKind
                let fileName: String
                let expectedBytes: Int
                if item.mediaType.isVideo {
                    kind = .fullRAW
                    fileName = item.primaryFileName
                    expectedBytes = Int(item.jpgSize)
                } else if preferRAW && item.mediaType.hasRAW {
                    kind = .fullRAW
                    fileName = item.rawFileName
                    expectedBytes = Int(item.rawSize)
                } else {
                    kind = .fullJPG
                    fileName = item.primaryFileName
                    expectedBytes = Int(item.jpgSize > 0 ? item.jpgSize : item.rawSize)
                }

                downloadTask = GalleryDownloadTaskState(
                    fileName: fileName,
                    receivedBytes: 0,
                    totalBytes: expectedBytes,
                    speedMBps: lastSpeedMBps,
                    batchIndex: idx + 1,
                    batchTotal: toDownload.count
                )

                do {
                    let (data, speed) = try await client.streamAsset(
                        objID: item.objID,
                        kind: kind,
                        emitPrefixData: false,
                        onStreamUpdate: { [weak self] _, received, total, mbps in
                            Task { @MainActor in
                                self?.downloadTask = GalleryDownloadTaskState(
                                    fileName: fileName,
                                    receivedBytes: received,
                                    totalBytes: total,
                                    speedMBps: mbps,
                                    batchIndex: idx + 1,
                                    batchTotal: toDownload.count
                                )
                                if mbps > 0 { self?.lastSpeedMBps = mbps }
                            }
                        }
                    )
                    if speed > 0 { lastSpeedMBps = speed }

                    let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
                    try data.write(to: tmpURL, options: .atomic)
                    defer { try? FileManager.default.removeItem(at: tmpURL) }

                    try await saveFileToPhotoLibrary(url: tmpURL, isVideo: item.mediaType.isVideo)
                    savedObjIDs.insert(item.objID)
                    savedCount += 1
                } catch {
                    showBanner("\(fileName): \(error.localizedDescription)")
                    break
                }
            }

            downloadTask = nil
            if savedCount > 0 {
                let speedStr = String(format: "%.1f MB/s", lastSpeedMBps)
                showBanner(lang.t(
                    "Saved \(savedCount) item(s) to Photos (\(speedStr))",
                    "已保存 \(savedCount) 张到系统相册 (\(speedStr))"
                ))
            }
        }
    }

    func cancelDownload() {
        client.cancelActiveTransfer()
        downloadTask = nil
    }

    func prepareShareFile(for item: CameraPhotoItem) async -> URL? {
        if let cachedURL = cache.previewDataURL(for: item.cacheKey) {
            let dst = FileManager.default.temporaryDirectory.appendingPathComponent(item.primaryFileName)
            try? FileManager.default.removeItem(at: dst)
            if (try? FileManager.default.copyItem(at: cachedURL, to: dst)) != nil {
                return dst
            }
        }
        guard client.isConnected else { return nil }
        do {
            let (data, _) = try await client.streamAsset(
                objID: item.objID,
                kind: item.mediaType.hasJPEG ? .fullJPG : .preview,
                emitPrefixData: false,
                onStreamUpdate: { _, _, _, _ in }
            )
            let dst = FileManager.default.temporaryDirectory.appendingPathComponent(item.primaryFileName)
            try data.write(to: dst, options: .atomic)
            return dst
        } catch {
            return nil
        }
    }

    // MARK: - Cache Management

    func refreshCacheSize() {
        Task.detached(priority: .utility) {
            let sz = GalleryImageCache.shared.diskUsageBytes()
            await MainActor.run { self.cacheSizeBytes = sz }
        }
    }

    func clearCache() {
        cache.clearAll()
        thumbnails.removeAll()
        thumbLRUOrder.removeAll()
        previewImages.removeAll()
        metadataByID.removeAll()
        cacheSizeBytes = 0
    }

    private func showBanner(_ msg: String) {
        bannerMessage = msg
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if bannerMessage == msg { bannerMessage = nil }
        }
    }

    private func saveFileToPhotoLibrary(url: URL, isVideo: Bool) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCreationRequest.forAsset()
            let opts = PHAssetResourceCreationOptions()
            opts.shouldMoveFile = false
            req.addResource(with: isVideo ? .video : .photo, fileURL: url, options: opts)
        }
    }
}
