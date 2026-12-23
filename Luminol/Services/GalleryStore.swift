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

    // Bounded in-memory thumbnail & preview maps keyed by stable `cacheKey`
    // (NEVER by ephemeral camera `objID`, which shifts +1 whenever a new photo is taken!)
    @Published private(set) var thumbnails: [String: UIImage] = [:]
    @Published private(set) var metadataByKey: [String: PhotoExifMetadata] = [:]
    @Published private(set) var previewImages: [String: UIImage] = [:]

    // Active full-screen viewer streaming state
    @Published private(set) var streamingKey: String? = nil
    @Published private(set) var streamingProgress: Double = 0
    @Published private(set) var lastSpeedMBps: Double = 0

    // Download & save status
    @Published private(set) var downloadTask: GalleryDownloadTaskState? = nil
    @Published private(set) var savedKeys: Set<String> = []
    @Published var bannerMessage: String? = nil
    @Published private(set) var cacheSizeBytes: Int64 = 0

    private let client = GalleryClient()
    private let cache = GalleryImageCache.shared
    private let decodeQueue = DispatchQueue(label: "com.lumimod.luminol.gallery.decode", qos: .userInitiated)

    // Monotonic catalog generation: invalidates any in-flight objID thumbnail batch on rescan
    private var catalogGeneration: UInt64 = 0

    // LRU order tracking for bounded `thumbnails` dictionary (keyed by cacheKey)
    private var thumbLRUOrder: [String] = []

    // Coalesced batch-thumbnail queue (keyed by stable cacheKey; resolved to current objID at send time)
    private var pendingThumbKeys: [String] = []
    private var pendingThumbKeySet: Set<String> = []
    private var thumbFlushTask: Task<Void, Never>?
    private var isFetchingThumbBatch = false

    // Active viewer stream, download & discovery loop
    private var activePreviewTask: Task<Void, Never>?
    private var activeViewerKey: String?
    private var isPrefetchingPreview = false
    private var viewerGeneration: UInt64 = 0
    private var connectGeneration: UInt64 = 0
    private var downloadJobTask: Task<Void, Never>?
    private var isDiscovering = false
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

        client.onUnexpectedDisconnect = { [weak self] in
            Task { @MainActor in
                self?.handleUnexpectedDisconnect()
            }
        }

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

    private func handleUnexpectedDisconnect() {
        guard connectionState.isConnected else { return }
        catalogGeneration &+= 1
        activePreviewTask?.cancel()
        downloadJobTask?.cancel()
        thumbFlushTask?.cancel()
        thumbFlushTask = nil
        pendingThumbKeys.removeAll()
        pendingThumbKeySet.removeAll()
        streamingKey = nil
        isPrefetchingPreview = false
        connectionState = .disconnected
    }

    private func handleMemoryWarning() {
        cache.purgeMemoryCaches()
        if let cur = activeViewerKey {
            let keep = previewImages[cur]
            previewImages.removeAll(keepingCapacity: false)
            if let keep { previewImages[cur] = keep }
        } else {
            previewImages.removeAll(keepingCapacity: false)
        }
        if thumbnails.count > 48 {
            let keepKeys = Set(thumbLRUOrder.suffix(48))
            thumbnails = thumbnails.filter { keepKeys.contains($0.key) }
            thumbLRUOrder = thumbLRUOrder.filter { keepKeys.contains($0) }
        }
    }

    private func putThumbnail(_ img: UIImage, for key: String) {
        thumbnails[key] = img
        if let existing = thumbLRUOrder.firstIndex(of: key) {
            thumbLRUOrder.remove(at: existing)
        }
        thumbLRUOrder.append(key)
        while thumbLRUOrder.count > Self.maxInMemoryThumbnails {
            let oldest = thumbLRUOrder.removeFirst()
            thumbnails.removeValue(forKey: oldest)
        }
    }

    private func prunePreviews(keeping keepKeys: Set<String>) {
        guard previewImages.count > keepKeys.count else { return }
        for k in Array(previewImages.keys) where !keepKeys.contains(k) {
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
        guard !isDiscovering else { return }
        isDiscovering = true
        let wasConnected = connectionState.isConnected
        if !wasConnected && !silent { connectionState = .discovering }
        let extra = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)

        Task.detached(priority: .userInitiated) {
            let found = BUDPReceiver.discoverCameras(extraHosts: extra.isEmpty ? [] : [extra], timeoutSec: 1.2)
            await MainActor.run {
                self.isDiscovering = false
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
        connectGeneration &+= 1
        let gen = connectGeneration
        connectionState = .connecting(trimmed)

        Task {
            do {
                let info = try await client.connect(host: trimmed, port: port, preferHighSpeed: preferHighSpeed)
                guard connectGeneration == gen else {
                    await client.disconnect()
                    return
                }
                connectionState = .connected(
                    host: trimmed,
                    model: info.model.isEmpty ? "LUMIX DC-S5" : info.model,
                    budp: info.supportsBUDP,
                    highSpeed: info.isHighSpeed
                )
                await reloadCatalog(forceRescan: false)
            } catch {
                guard connectGeneration == gen else { return }
                connectionState = .failed(error.localizedDescription)
            }
        }
    }

    func disconnect() {
        connectGeneration &+= 1
        catalogGeneration &+= 1
        activePreviewTask?.cancel()
        downloadJobTask?.cancel()
        thumbFlushTask?.cancel()
        thumbFlushTask = nil
        pendingThumbKeys.removeAll()
        pendingThumbKeySet.removeAll()
        activeViewerKey = nil
        streamingKey = nil
        isPrefetchingPreview = false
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

        // Invalidate any in-flight objID thumbnail batch before camera re-indexes obj_ids!
        catalogGeneration &+= 1
        let gen = catalogGeneration
        thumbFlushTask?.cancel()
        thumbFlushTask = nil
        pendingThumbKeys.removeAll()
        pendingThumbKeySet.removeAll()
        if isFetchingThumbBatch {
            client.cancelActiveTransfer()
        }

        do {
            let fetched = try await client.listItems(slot: .all, forceRescan: forceRescan)
            guard catalogGeneration == gen else { return }
            // Globally merge-sort SD1 + SD2 newest-first so date sections & viewer swipe order match 1:1
            let sorted = fetched.sorted { a, b in
                if a.captureDate != b.captureDate { return a.captureDate > b.captureDate }
                if a.dirName != b.dirName { return a.dirName > b.dirName }
                if a.stem != b.stem { return a.stem > b.stem }
                return a.slotIndex < b.slotIndex
            }
            self.items = sorted
            if !hasBothSlots { slotFilter = .all }

            // Warm first viewport of cached thumbs & metadata off-main (keyed by stable cacheKey),
            // and immediately queue any newly captured top items that aren't cached yet!
            let sample = Array(sorted.prefix(36))
            Task.detached(priority: .userInitiated) {
                var warmThumbs: [(String, UIImage)] = []
                var warmMeta: [String: PhotoExifMetadata] = [:]
                for it in sample {
                    let key = it.cacheKey
                    if let img = GalleryImageCache.shared.thumbnail(for: key) {
                        warmThumbs.append((key, img))
                    }
                    if let m = GalleryImageCache.shared.metadata(for: key) {
                        warmMeta[key] = m
                    }
                }
                let finalThumbs = warmThumbs
                let finalMeta = warmMeta
                await MainActor.run {
                    guard self.catalogGeneration == gen else { return }
                    for (key, img) in finalThumbs where self.thumbnails[key] == nil {
                        self.putThumbnail(img, for: key)
                    }
                    for (k, v) in finalMeta where self.metadataByKey[k] == nil {
                        self.metadataByKey[k] = v
                    }
                    // Ensure newly shot top photos fetch their thumbnails immediately
                    for it in sample.prefix(18) where self.thumbnails[it.cacheKey] == nil {
                        self.requestThumbnailIfNeeded(for: it)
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
        let key = item.cacheKey
        if thumbnails[key] != nil { return }
        if let mem = cache.memoryThumbnail(for: key) {
            putThumbnail(mem, for: key)
            return
        }
        guard !pendingThumbKeySet.contains(key) else { return }
        pendingThumbKeySet.insert(key)
        let gen = catalogGeneration

        Task.detached(priority: .userInitiated) {
            if let disk = GalleryImageCache.shared.thumbnail(for: key) {
                await MainActor.run {
                    self.putThumbnail(disk, for: key)
                    self.pendingThumbKeySet.remove(key)
                }
                return
            }
            await MainActor.run {
                guard self.client.isConnected, self.catalogGeneration == gen else {
                    self.pendingThumbKeySet.remove(key)
                    return
                }
                self.pendingThumbKeys.append(key)
                if self.thumbFlushTask == nil {
                    self.thumbFlushTask = Task {
                        do {
                            try await Task.sleep(nanoseconds: 25_000_000)
                        } catch {
                            return
                        }
                        guard !Task.isCancelled else { return }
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

        while !pendingThumbKeys.isEmpty && client.isConnected {
            // Completely yield the link while full-screen viewer or download is active!
            if activeViewerKey != nil || streamingKey != nil || downloadTask != nil {
                try? await Task.sleep(nanoseconds: 150_000_000)
                continue
            }
            let gen = catalogGeneration
            let batchCount = min(GalleryProtocol.thumbBatchMax, pendingThumbKeys.count)
            let batchKeys = Array(pendingThumbKeys.prefix(batchCount))
            pendingThumbKeys.removeFirst(batchCount)
            for k in batchKeys { pendingThumbKeySet.remove(k) }

            // Resolve stable cacheKeys -> current catalog objIDs right before sending
            var keyByObjID: [UInt32: String] = [:]
            var batchIDs: [UInt32] = []
            let itemsByKey = Dictionary(items.map { ($0.cacheKey, $0) }, uniquingKeysWith: { first, _ in first })
            for k in batchKeys {
                if thumbnails[k] == nil, let it = itemsByKey[k] {
                    batchIDs.append(it.objID)
                    keyByObjID[it.objID] = k
                }
            }
            guard !batchIDs.isEmpty else { continue }

            do {
                let (decoded, speed) = try await client.fetchThumbBatch(objIDs: batchIDs)
                // Discard if catalog was rescanned mid-flight (objIDs shifted!)
                guard catalogGeneration == gen else { break }
                if speed > 0 { lastSpeedMBps = speed }
                for (oid, jpegData) in decoded {
                    guard let key = keyByObjID[oid] else { continue }
                    if let img = cache.storeThumbnail(data: jpegData, for: key) {
                        putThumbnail(img, for: key)
                    }
                }
            } catch {
                // Re-queue failed keys if batch was cancelled (e.g., viewer preempted it)
                if catalogGeneration == gen && client.isConnected {
                    for k in batchKeys where thumbnails[k] == nil && !pendingThumbKeySet.contains(k) {
                        pendingThumbKeySet.insert(k)
                        pendingThumbKeys.append(k)
                    }
                }
                if activeViewerKey == nil && client.isConnected && !pendingThumbKeys.isEmpty {
                    // Viewer already closed while preempted batch was unwinding: continue cleanly
                    continue
                }
                break
            }
        }
    }

    // MARK: - Ordered Viewer Pipeline: (1) EXIF+GPS -> (2) Streaming Crisp Preview -> (3) Next Prefetch

    func openViewerItem(_ item: CameraPhotoItem, in list: [CameraPhotoItem]) {
        viewerGeneration &+= 1
        let gen = viewerGeneration
        let itemKey = item.cacheKey
        activeViewerKey = itemKey
        activePreviewTask?.cancel()

        // Immediately preempt any running grid thumbnail batch, previous photo preview, or neighbor prefetch!
        if isFetchingThumbBatch || streamingKey != nil || isPrefetchingPreview {
            client.cancelActiveTransfer()
            streamingKey = nil
            isPrefetchingPreview = false
        }

        // Strict sliding-window memory cap: keep ONLY [prev, current, next] in RAM!
        var keepKeys: Set<String> = [itemKey]
        var nextItem: CameraPhotoItem? = nil
        if let idx = list.firstIndex(where: { $0.cacheKey == itemKey }) {
            if idx > 0 { keepKeys.insert(list[idx - 1].cacheKey) }
            if idx + 1 < list.count {
                keepKeys.insert(list[idx + 1].cacheKey)
                nextItem = list[idx + 1]
            }
        }
        prunePreviews(keeping: keepKeys)

        activePreviewTask = Task {
            // Step 1: Sync EXIF + GPS FIRST (~25 ms over TCP) so parameters & map appear right away!
            await loadMetadataOrdered(for: item)
            guard !Task.isCancelled, viewerGeneration == gen else { return }

            // Step 2: Check L1/L2 preview cache off-main before hitting BUDP
            if previewImages[itemKey] == nil {
                let cachedImg: UIImage? = await Task.detached(priority: .userInitiated) {
                    GalleryImageCache.shared.preview(for: itemKey)
                }.value
                guard !Task.isCancelled, viewerGeneration == gen else { return }

                if let cachedImg {
                    previewImages[itemKey] = cachedImg
                    streamingKey = nil
                    streamingProgress = 1.0
                } else if client.isConnected {
                    streamingKey = itemKey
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

            let nbKey = nb.cacheKey
            if previewImages[nbKey] == nil {
                let cachedNb: UIImage? = await Task.detached(priority: .utility) {
                    GalleryImageCache.shared.preview(for: nbKey)
                }.value
                guard !Task.isCancelled, viewerGeneration == gen else { return }
                if let cachedNb {
                    previewImages[nbKey] = cachedNb
                } else {
                    isPrefetchingPreview = true
                    defer { isPrefetchingPreview = false }
                    await streamPreviewInternal(for: nb, generation: gen, isPrefetch: true)
                }
            }
        }
    }

    func closeViewer() {
        viewerGeneration &+= 1
        activeViewerKey = nil
        activePreviewTask?.cancel()
        activePreviewTask = nil
        if streamingKey != nil || isPrefetchingPreview {
            client.cancelActiveTransfer()
            streamingKey = nil
            isPrefetchingPreview = false
        }
        // Release decoded full-screen preview bitmaps immediately when closing viewer
        previewImages.removeAll(keepingCapacity: false)

        // Resume any grid thumbnail batches that were preempted while viewing full-screen
        if !pendingThumbKeys.isEmpty && client.isConnected && !isFetchingThumbBatch {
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
        final class DecodeGate: @unchecked Sendable {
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
                        if !isPrefetch && self.viewerGeneration == gen && self.activeViewerKey == key {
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
                                    if self.viewerGeneration == gen && self.activeViewerKey == key && self.streamingKey == key {
                                        self.previewImages[key] = partialImg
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
                previewImages[key] = finalImg
                if thumbnails[key] == nil { putThumbnail(finalImg, for: key) }
            }

            if let imgExif {
                let merged = metadataByKey[key]?.merged(with: imgExif) ?? imgExif
                metadataByKey[key] = merged
                cache.storeMetadata(merged, for: key)
            }

            if !isPrefetch && activeViewerKey == key {
                streamingKey = nil
                streamingProgress = 1.0
            }
        } catch {
            if !isPrefetch && viewerGeneration == gen && activeViewerKey == key {
                streamingKey = nil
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
        let oid = item.objID
        let key = item.cacheKey
        if metadataByKey[key] != nil { return }
        let cachedMeta: PhotoExifMetadata? = await Task.detached(priority: .userInitiated) {
            GalleryImageCache.shared.metadata(for: key)
        }.value
        if let cachedMeta {
            metadataByKey[key] = cachedMeta
            return
        }
        guard client.isConnected else { return }
        do {
            let meta = try await client.fetchMetadata(objID: oid)
            let merged = metadataByKey[key]?.merged(with: meta) ?? meta
            metadataByKey[key] = merged
            cache.storeMetadata(merged, for: key)
            if merged.hasGPS, let idx = items.firstIndex(where: { $0.cacheKey == key }) {
                items[idx].knownHasGPS = true
            }
        } catch {
            // Will still be enriched from JPEG ImageIO once preview finishes
        }
    }

    // MARK: - Full-Res Download to iOS Photos Library

    func downloadAndSave(items toDownload: [CameraPhotoItem], preferRAW: Bool, lang: AppLanguage) {
        guard client.isConnected, downloadJobTask == nil, !toDownload.isEmpty else { return }
        activePreviewTask?.cancel()
        if streamingKey != nil || isPrefetchingPreview || isFetchingThumbBatch {
            client.cancelActiveTransfer()
            streamingKey = nil
            isPrefetchingPreview = false
        }

        downloadJobTask = Task {
            defer {
                self.downloadTask = nil
                self.downloadJobTask = nil
                if let curKey = self.activeViewerKey, self.previewImages[curKey] == nil,
                   let curItem = self.items.first(where: { $0.cacheKey == curKey }) {
                    self.openViewerItem(curItem, in: self.filteredItems)
                }
            }

            let rwAuth = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            let canUseAlbum = (rwAuth == .authorized || rwAuth == .limited)
            var canAddPhotos = canUseAlbum
            if !canAddPhotos {
                let addAuth = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
                canAddPhotos = (addAuth == .authorized || addAuth == .limited)
            }
            guard canAddPhotos else {
                showBanner(lang.t("Photos access denied. Enable in iOS Settings.", "未授予相册写入权限，请在系统设置中开启。"))
                return
            }

            let targetAlbum: PHAssetCollection? = canUseAlbum ? await ensureLuminolAlbum() : nil

            let batchDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("LuminolDL-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: batchDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: batchDir) }

            var savedCount = 0
            var savedIntoAlbum = false
            for (idx, item) in toDownload.enumerated() {
                guard !Task.isCancelled else { break }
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
                    // Force .JPG extension when saving embedded JPEG from a RAW-only .RW2
                    fileName = item.mediaType.hasJPEG ? item.primaryFileName : "\(item.stem).JPG"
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

                let tmpURL = batchDir.appendingPathComponent(fileName)
                defer { try? FileManager.default.removeItem(at: tmpURL) }

                do {
                    // Stream directly to disk so 4K videos & 96MP RAWs use constant ~1 MB RAM
                    let speed = try await client.streamAssetToFile(
                        objID: item.objID,
                        kind: kind,
                        destinationURL: tmpURL,
                        onProgress: { [weak self] received, total, mbps in
                            Task { @MainActor in
                                guard let self, self.downloadJobTask != nil else { return }
                                self.downloadTask = GalleryDownloadTaskState(
                                    fileName: fileName,
                                    receivedBytes: received,
                                    totalBytes: total,
                                    speedMBps: mbps,
                                    batchIndex: idx + 1,
                                    batchTotal: toDownload.count
                                )
                                if mbps > 0 { self.lastSpeedMBps = mbps }
                            }
                        }
                    )
                    if speed > 0 { lastSpeedMBps = speed }

                    let addedToAlbum = try await saveFileToPhotoLibrary(
                        url: tmpURL,
                        isVideo: item.mediaType.isVideo,
                        album: targetAlbum
                    )
                    if addedToAlbum { savedIntoAlbum = true }
                    savedKeys.insert(item.cacheKey)
                    savedCount += 1
                } catch {
                    if case GalleryClientError.cancelled = error { break }
                    if case BUDPError.cancelled = error { break }
                    showBanner("\(fileName): \(error.localizedDescription)")
                    break
                }
            }

            if savedCount > 0 {
                let speedStr = String(format: "%.1f MB/s", lastSpeedMBps)
                if savedIntoAlbum {
                    showBanner(lang.t(
                        "Saved \(savedCount) item(s) to \"\(Self.photosAlbumTitle)\" album (\(speedStr))",
                        "已保存 \(savedCount) 张到「\(Self.photosAlbumTitle)」相簿 (\(speedStr))"
                    ))
                } else {
                    showBanner(lang.t(
                        "Saved \(savedCount) item(s) to Photos (\(speedStr))",
                        "已保存 \(savedCount) 张到系统相册 (\(speedStr))"
                    ))
                }
            }
        }
    }

    func cancelDownload() {
        downloadJobTask?.cancel()
        client.cancelActiveTransfer()
    }

    func prepareShareFile(for item: CameraPhotoItem) async -> URL? {
        let shareDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LuminolShare-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)

        if item.mediaType.isVideo {
            guard client.isConnected else {
                try? FileManager.default.removeItem(at: shareDir)
                return nil
            }
            let dst = shareDir.appendingPathComponent(item.primaryFileName)
            do {
                _ = try await client.streamAssetToFile(
                    objID: item.objID,
                    kind: .fullRAW,
                    destinationURL: dst,
                    onProgress: { _, _, _ in }
                )
                return dst
            } catch {
                try? FileManager.default.removeItem(at: shareDir)
                return nil
            }
        }

        // Photo share always produces a JPEG file (use .JPG extension even for RAW-only items)
        let shareName = item.mediaType.hasJPEG ? item.primaryFileName : "\(item.stem).JPG"
        let dst = shareDir.appendingPathComponent(shareName)
        if let cachedURL = cache.previewDataURL(for: item.cacheKey) {
            if (try? FileManager.default.copyItem(at: cachedURL, to: dst)) != nil {
                return dst
            }
        }
        guard client.isConnected else {
            try? FileManager.default.removeItem(at: shareDir)
            return nil
        }
        do {
            _ = try await client.streamAssetToFile(
                objID: item.objID,
                kind: item.mediaType.hasJPEG ? .fullJPG : .preview,
                destinationURL: dst,
                onProgress: { _, _, _ in }
            )
            return dst
        } catch {
            try? FileManager.default.removeItem(at: shareDir)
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
        thumbnails.removeAll()
        thumbLRUOrder.removeAll()
        previewImages.removeAll()
        metadataByKey.removeAll()
        cacheSizeBytes = 0
        cache.clearAll { [weak self] in
            self?.refreshCacheSize()
        }
    }

    func notifyBanner(_ msg: String) {
        showBanner(msg)
    }

    private func showBanner(_ msg: String) {
        bannerMessage = msg
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if bannerMessage == msg { bannerMessage = nil }
        }
    }

    private static let photosAlbumTitle = "Luminol"

    private func fetchLuminolAlbum() -> PHAssetCollection? {
        let opts = PHFetchOptions()
        opts.predicate = NSPredicate(format: "title = %@", Self.photosAlbumTitle)
        return PHAssetCollection.fetchAssetCollections(
            with: .album,
            subtype: .albumRegular,
            options: opts
        ).firstObject
    }

    private func ensureLuminolAlbum() async -> PHAssetCollection? {
        if let existing = fetchLuminolAlbum() {
            return existing
        }
        var createdID: String?
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let req = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(
                    withTitle: Self.photosAlbumTitle
                )
                createdID = req.placeholderForCreatedAssetCollection.localIdentifier
            }
        } catch {
            return nil
        }
        if let createdID {
            return PHAssetCollection.fetchAssetCollections(
                withLocalIdentifiers: [createdID],
                options: nil
            ).firstObject ?? fetchLuminolAlbum()
        }
        return fetchLuminolAlbum()
    }

    /// Saves the untouched original media file to Photos (preserving EXIF capture date & WGS-84 GPS)
    /// and appends it to the custom `"Luminol"` album so newly downloaded items appear at the end.
    /// Returns `true` if the asset was also added to the custom album.
    private func saveFileToPhotoLibrary(
        url: URL,
        isVideo: Bool,
        album: PHAssetCollection?
    ) async throws -> Bool {
        if let album {
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let req = PHAssetCreationRequest.forAsset()
                    let opts = PHAssetResourceCreationOptions()
                    opts.shouldMoveFile = false
                    req.addResource(with: isVideo ? .video : .photo, fileURL: url, options: opts)
                    if let placeholder = req.placeholderForCreatedAsset,
                       let albumReq = PHAssetCollectionChangeRequest(for: album) {
                        albumReq.addAssets([placeholder] as NSFastEnumeration)
                    }
                }
                return true
            } catch {
                // Fallback if the custom album was deleted or restricted under Limited Photos access
            }
        }
        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCreationRequest.forAsset()
            let opts = PHAssetResourceCreationOptions()
            opts.shouldMoveFile = false
            req.addResource(with: isVideo ? .video : .photo, fileURL: url, options: opts)
        }
        return false
    }
}
