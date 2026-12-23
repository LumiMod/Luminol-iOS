import Foundation
import SwiftUI
import UIKit
import Photos

/// Main-actor state store driving the Luminol iOS Gallery tab, streaming photo viewer,
/// coalesced BUDP batch thumbnail engine, neighbor prefetcher, and Photos library downloads.
@MainActor
final class GalleryStore: ObservableObject {
    static let shared = GalleryStore()

    private static let kLastHost = "luminol.gallery.lastHost"
    private static let kPreferHighSpeed = "luminol.gallery.preferHighSpeed"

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
    @Published var mediaFilter: GalleryMediaFilter = .all
    @Published private(set) var items: [CameraPhotoItem] = []
    @Published private(set) var isLoadingList = false

    // Thumbnail & EXIF maps keyed by objID for snappy SwiftUI updates
    @Published private(set) var thumbnails: [UInt32: UIImage] = [:]
    @Published private(set) var metadataByID: [UInt32: PhotoExifMetadata] = [:]

    // Active full-screen viewer streaming preview state
    @Published private(set) var previewImages: [UInt32: UIImage] = [:]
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

    // Coalesced batch-thumbnail queue
    private var pendingThumbIDs: [UInt32] = []
    private var pendingThumbSet: Set<UInt32> = []
    private var thumbFlushTask: Task<Void, Never>?
    private var isFetchingThumbBatch = false

    // Active viewer stream & predictive neighbor prefetch
    private var activePreviewTask: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?
    private var activeViewerObjID: UInt32?
    private var autoDiscoveryTask: Task<Void, Never>?

    private init() {
        self.manualHost = UserDefaults.standard.string(forKey: Self.kLastHost) ?? GalleryProtocol.defaultAPHost
        if UserDefaults.standard.object(forKey: Self.kPreferHighSpeed) != nil {
            self.preferHighSpeed = UserDefaults.standard.bool(forKey: Self.kPreferHighSpeed)
        } else {
            self.preferHighSpeed = true
        }
        refreshCacheSize()
    }

    // MARK: - Filtered Catalog

    var filteredItems: [CameraPhotoItem] {
        items.filter { item in
            switch slotFilter {
            case .all: break
            case .sd1: if item.slotIndex != 0 { return false }
            case .sd2: if item.slotIndex != 1 { return false }
            }
            switch mediaFilter {
            case .all:       return true
            case .photos:    return !item.mediaType.isVideo
            case .rawOnly:   return item.mediaType.hasRAW
            case .geotagged:
                if item.knownHasGPS { return true }
                return metadataByID[item.objID]?.hasGPS ?? false
            }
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
        prefetchTask?.cancel()
        thumbFlushTask?.cancel()
        pendingThumbIDs.removeAll()
        pendingThumbSet.removeAll()
        streamingObjID = nil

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
            // Warm L1/L2 cached thumbnails & metadata off-main so scrolling stays 60fps
            let sample = Array(fetched.prefix(80))
            Task.detached(priority: .userInitiated) {
                var warmThumbs: [UInt32: UIImage] = [:]
                var warmMeta: [UInt32: PhotoExifMetadata] = [:]
                for it in sample {
                    if let img = GalleryImageCache.shared.thumbnail(for: it.cacheKey) {
                        warmThumbs[it.objID] = img
                    }
                    if let m = GalleryImageCache.shared.metadata(for: it.cacheKey) {
                        warmMeta[it.objID] = m
                    }
                }
                await MainActor.run {
                    for (k, v) in warmThumbs where self.thumbnails[k] == nil { self.thumbnails[k] = v }
                    for (k, v) in warmMeta where self.metadataByID[k] == nil { self.metadataByID[k] = v }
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
        // Fast synchronous L1 RAM hit (0 ms)
        if let mem = cache.memoryThumbnail(for: item.cacheKey) {
            thumbnails[item.objID] = mem
            return
        }
        let oid = item.objID
        let key = item.cacheKey
        guard !pendingThumbSet.contains(oid) else { return }
        pendingThumbSet.insert(oid)

        // Check L2 disk cache off-main; only enqueue network BUDP batch on disk miss
        Task.detached(priority: .userInitiated) {
            if let disk = GalleryImageCache.shared.thumbnail(for: key) {
                await MainActor.run {
                    self.thumbnails[oid] = disk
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
            // Pause grid thumb bursts while user is actively streaming a full-screen preview
            if streamingObjID != nil || downloadTask != nil {
                try? await Task.sleep(nanoseconds: 80_000_000)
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
                        thumbnails[oid] = img
                    }
                }
                refreshCacheSize()
            } catch {
                // Retry next time cell appears; ignore busy/cancel races cleanly
                break
            }
        }
    }

    // MARK: - Streaming Full-Screen Preview + Predictive Swipe Prefetcher

    func openViewerItem(_ item: CameraPhotoItem, in list: [CameraPhotoItem]) {
        activeViewerObjID = item.objID
        activePreviewTask?.cancel()
        prefetchTask?.cancel()

        // Abort any stale in-flight preview immediately (cancel-SACK releases BUDP in < 2 ms!)
        if streamingObjID != nil && streamingObjID != item.objID {
            client.cancelActiveTransfer()
            streamingObjID = nil
        }

        // Kick EXIF + GPS metadata fetch immediately
        loadMetadata(for: item)

        // Check L1/L2 preview cache first (0 ms!)
        if let cached = cache.preview(for: item.cacheKey) {
            previewImages[item.objID] = cached
            streamingObjID = nil
            streamingProgress = 1.0
            scheduleNeighborPrefetch(around: item, in: list)
            return
        }

        guard client.isConnected else { return }
        streamingObjID = item.objID
        streamingProgress = 0.02

        activePreviewTask = Task {
            await streamPreviewInternal(for: item, isPrefetch: false)
            if !Task.isCancelled && activeViewerObjID == item.objID {
                scheduleNeighborPrefetch(around: item, in: list)
            }
        }
    }

    func closeViewer() {
        activeViewerObjID = nil
        activePreviewTask?.cancel()
        prefetchTask?.cancel()
        if streamingObjID != nil {
            client.cancelActiveTransfer()
            streamingObjID = nil
        }
    }

    private func streamPreviewInternal(for item: CameraPhotoItem, isPrefetch: Bool) async {
        let decoder = StreamingImageDecoder(expectedTotal: max(128 * 1024, Int(item.primarySizeBytes)))
        let key = item.cacheKey
        let oid = item.objID

        do {
            let (jpegData, speed) = try await client.streamAsset(
                objID: oid,
                kind: .preview,
                emitPrefixData: !isPrefetch,
                onStreamUpdate: { [weak self] prefixData, received, total, speedMBps in
                    guard let self else { return }
                    let frac = total > 0 ? min(0.99, Double(received) / Double(total)) : 0
                    let liveImg: UIImage? = prefixData.flatMap { decoder.update(contiguousData: $0, isFinal: false) }
                    Task { @MainActor in
                        if !isPrefetch && self.activeViewerObjID == oid {
                            self.streamingProgress = frac
                            if speedMBps > 0 { self.lastSpeedMBps = speedMBps }
                            if let liveImg { self.previewImages[oid] = liveImg }
                        }
                    }
                }
            )

            if speed > 0 { lastSpeedMBps = speed }
            let finalImg = decoder.update(contiguousData: jpegData, isFinal: true)
                ?? cache.storePreview(data: jpegData, for: key)
            _ = cache.storePreview(data: jpegData, for: key)

            if let finalImg {
                previewImages[oid] = finalImg
                if thumbnails[oid] == nil { thumbnails[oid] = finalImg }
            }

            // Enrich EXIF + GPS directly from the received JPEG bytes via Apple ImageIO!
            if let imgExif = GalleryImageCache.extractExifFromImageData(jpegData, objID: oid) {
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
            if !isPrefetch && activeViewerObjID == oid {
                streamingObjID = nil
            }
        }
    }

    private func scheduleNeighborPrefetch(around current: CameraPhotoItem, in list: [CameraPhotoItem]) {
        guard client.isConnected, let idx = list.firstIndex(where: { $0.objID == current.objID }) else { return }
        var neighbors: [CameraPhotoItem] = []
        if idx + 1 < list.count { neighbors.append(list[idx + 1]) }
        if idx - 1 >= 0         { neighbors.append(list[idx - 1]) }

        prefetchTask = Task {
            // Brief grace pause so UI stays completely fluid
            try? await Task.sleep(nanoseconds: 120_000_000)
            for nb in neighbors {
                if Task.isCancelled || activeViewerObjID != current.objID { return }
                loadMetadata(for: nb)
                if cache.preview(for: nb.cacheKey) != nil {
                    if previewImages[nb.objID] == nil, let img = cache.preview(for: nb.cacheKey) {
                        previewImages[nb.objID] = img
                    }
                    continue
                }
                if streamingObjID != nil || downloadTask != nil { return }
                await streamPreviewInternal(for: nb, isPrefetch: true)
            }
        }
    }

    // MARK: - EXIF & GPS Metadata

    func loadMetadata(for item: CameraPhotoItem) {
        if metadataByID[item.objID] != nil { return }
        if let cached = cache.metadata(for: item.cacheKey) {
            metadataByID[item.objID] = cached
            return
        }
        guard client.isConnected else { return }
        let oid = item.objID
        let key = item.cacheKey
        Task {
            do {
                let meta = try await client.fetchMetadata(objID: oid)
                let merged = metadataByID[oid]?.merged(with: meta) ?? meta
                metadataByID[oid] = merged
                cache.storeMetadata(merged, for: key)
                if merged.hasGPS, let idx = items.firstIndex(where: { $0.objID == oid }) {
                    items[idx].knownHasGPS = true
                }
            } catch {
                // Metadata may be enriched once preview JPEG finishes
            }
        }
    }

    // MARK: - Full-Res Download to iOS Photos Library

    func downloadAndSave(items toDownload: [CameraPhotoItem], preferRAW: Bool, lang: AppLanguage) {
        guard client.isConnected, downloadTask == nil, !toDownload.isEmpty else { return }
        activePreviewTask?.cancel()
        prefetchTask?.cancel()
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

    /// Export a temporary file URL for iOS Share Sheet (uses cached preview or downloads full JPG).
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
