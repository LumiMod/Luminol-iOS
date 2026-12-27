import Foundation
import SwiftUI
import UIKit
import Photos

struct PhotoDateGroup: Identifiable, Equatable {
    let dateTitle: String
    let items: [LibraryAsset]
    var id: String { dateTitle }
}

/// Main-actor offline-first library & transfer coordinator backing the Luminol iOS Gallery tab:
///   - Durable SQLite3 catalog (`LibraryDatabase`) + non-evicted vault (`LocalMediaVault`)
///   - Online + Offline viewing (`All Photos` / `Downloaded` / `Collections`)
///   - Coalesced BUDP batch thumbnail engine with toggleable persistent thumbnail cache
///   - Favorites & custom Collections with yielding background auto-copy to App Private Vault
///     (ONLY explicit Download saves to Apple Photos!)
///   - Default 1-tap JPG download (no prompt) + optional JPG+RAW / RAW-only
///   - Atomic camera reconciliation (new / deleted / card-swap guard)
///   - Verified in-camera deletion (never touches local phone copies)
@MainActor
final class GalleryStore: ObservableObject {
    static let shared = GalleryStore()

    private static let kLastHost = "luminol.gallery.lastHost"
    private static let kLastLANHost = "luminol.gallery.lastLANHost"
    private static let kLastLANName = "luminol.gallery.lastLANName"
    private static let kPreferHighSpeed = "luminol.gallery.preferHighSpeed"
    private static let kKeepStreamedThumbs = "luminol.gallery.keepStreamedThumbs"
    private static let kSaveHDThumbnails = "luminol.gallery.saveHDThumbnails"
    private static let kAutoCopyOnFavorite = "luminol.gallery.autoCopyOnFavorite"
    private static let kAutoCopyPreferRAW = "luminol.gallery.autoCopyPreferRAW"
    private static let kLiveAutoSync = "luminol.gallery.liveAutoSync"
    private static let maxInMemoryThumbBytes = 24 * 1024 * 1024
    private static let maxPendingThumbQueue = 96
    private static let dayHeaderFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    // MARK: - Published Connection & Settings

    @Published private(set) var connectionState: GalleryConnectionState = .disconnected {
        didSet {
            if oldValue.isConnected != connectionState.isConnected {
                rebuildDisplaySnapshots()
            }
        }
    }
    @Published private(set) var discoveredCameras: [DiscoveredGalleryCamera] = []
    @Published private(set) var cameraSupportsDelete: Bool = false
    @Published private(set) var cameraSupportsLiveSync: Bool = false
    @Published private(set) var latestArrivedAssetHash: String? = nil

    @Published var manualHost: String {
        didSet { UserDefaults.standard.set(manualHost, forKey: Self.kLastHost) }
    }
    @Published var preferHighSpeed: Bool {
        didSet { UserDefaults.standard.set(preferHighSpeed, forKey: Self.kPreferHighSpeed) }
    }
    @Published var keepStreamedThumbnails: Bool {
        didSet { UserDefaults.standard.set(keepStreamedThumbnails, forKey: Self.kKeepStreamedThumbs) }
    }
    @Published var saveHDThumbnails: Bool {
        didSet { UserDefaults.standard.set(saveHDThumbnails, forKey: Self.kSaveHDThumbnails) }
    }
    @Published var autoCopyOnFavorite: Bool {
        didSet { UserDefaults.standard.set(autoCopyOnFavorite, forKey: Self.kAutoCopyOnFavorite) }
    }
    @Published var autoCopyPreferRAW: Bool {
        didSet { UserDefaults.standard.set(autoCopyPreferRAW, forKey: Self.kAutoCopyPreferRAW) }
    }
    @Published var liveAutoSync: Bool {
        didSet { UserDefaults.standard.set(liveAutoSync, forKey: Self.kLiveAutoSync) }
    }

    // MARK: - Published Library & View State

    @Published var viewMode: GalleryViewMode = .allPhotos
    @Published var slotFilter: GallerySlotFilter = .all {
        didSet {
            if oldValue != slotFilter {
                rebuildDisplaySnapshots()
            }
        }
    }
    @Published var downloadedFilter: DownloadedFilterMode = .all {
        didSet {
            if oldValue != downloadedFilter {
                rebuildDisplaySnapshots()
            }
        }
    }

    @Published private(set) var allAssets: [LibraryAsset] = []
    @Published private(set) var allPhotosDisplayAssets: [LibraryAsset] = []
    @Published private(set) var allPhotosDateGroups: [PhotoDateGroup] = []
    @Published private(set) var downloadedAssets: [LibraryAsset] = []
    @Published private(set) var downloadedDateGroups: [PhotoDateGroup] = []
    @Published private(set) var liveRefsByHash: [String: [LiveCameraRef]] = [:]
    @Published private(set) var collections: [PhotoCollection] = []
    @Published private(set) var isLoadingList = false
    @Published private(set) var isDeletingFromCamera = false

    // Bounded in-memory thumbnail & preview caches keyed strictly by deterministic `assetHash`
    @Published private(set) var thumbnails: [String: UIImage] = [:]
    @Published private(set) var metadataByKey: [String: PhotoExifMetadata] = [:]
    @Published private(set) var previewImages: [String: UIImage] = [:]

    // Active full-screen viewer streaming state
    @Published private(set) var streamingKey: String? = nil
    @Published private(set) var streamingProgress: Double = 0
    @Published private(set) var lastSpeedMBps: Double = 0

    // Download, Background Auto-Copy & Storage Accounting
    @Published private(set) var downloadTask: GalleryDownloadTaskState? = nil
    @Published private(set) var activeBackgroundCopyHash: String? = nil
    @Published private(set) var backgroundCopyProgress: Double = 0
    @Published private(set) var bannerMessage: String? = nil
    @Published private(set) var storageBreakdown: VaultStorageBreakdown = .zero

    /// Back-compat computed property for legacy callers.
    var cacheSizeBytes: Int64 { storageBreakdown.ephemeralCacheBytes }

    private let client = GalleryClient()
    private let cache = GalleryImageCache.shared
    private let vault = LocalMediaVault.shared
    private let db = LibraryDatabase.shared
    private let decodeQueue = DispatchQueue(label: "com.lumimod.luminol.gallery.decode", qos: .userInitiated)

    // Fast lookup map refreshed whenever `allAssets` reloads
    private var assetByHash: [String: LibraryAsset] = [:]

    // Monotonic generations
    private var catalogGeneration: UInt64 = 0
    private var viewerGeneration: UInt64 = 0
    private var connectGeneration: UInt64 = 0
    private var backgroundCopyGen: UInt64 = 0

    // Byte-cost LRU order tracking for bounded RAM `thumbnails` (P2-13)
    private var thumbLRUOrder: [String] = []
    private var thumbByteCosts: [String: Int] = [:]
    private var thumbTotalBytes: Int = 0

    // Coalesced batch-thumbnail queue (keyed by deterministic `assetHash`)
    private var pendingThumbHashes: [String] = []
    private var pendingThumbHashSet: Set<String> = []
    private var thumbFlushTask: Task<Void, Never>?
    private var isFetchingThumbBatch = false

    // Background Vault copy worker
    private var backgroundCopyTask: Task<Void, Never>?
    private var backgroundCopyQueue: [String] = []

    // Active viewer / download / discovery / live-sync tasks
    private var activePreviewTask: Task<Void, Never>?
    private var activeViewerKey: String?
    private var isPrefetchingPreview = false
    private var downloadJobTask: Task<Void, Never>?
    private var isDownloading: Bool { downloadJobTask != nil }
    private var isPreparingShareFile = false
    private var isDiscovering = false
    private var lastLANHost: String?
    private var lastLANName: String?
    private var userManuallyDisconnected = false
    private var autoDiscoveryTask: Task<Void, Never>?
    private var liveSyncTask: Task<Void, Never>?
    private var lastSeenChangeSeq: UInt32? = nil
    private var emptyLiveRecheckRemaining: Int = 0
    private var memWarnObserver: NSObjectProtocol?

    private init() {
        let ud = UserDefaults.standard
        self.manualHost = ud.string(forKey: Self.kLastHost) ?? GalleryProtocol.defaultAPHost
        if let savedLAN = ud.string(forKey: Self.kLastLANHost)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !savedLAN.isEmpty,
           !Self.isCameraAPHost(savedLAN) {
            self.lastLANHost = savedLAN
        }
        self.lastLANName = ud.string(forKey: Self.kLastLANName)
        self.preferHighSpeed = ud.object(forKey: Self.kPreferHighSpeed) != nil ? ud.bool(forKey: Self.kPreferHighSpeed) : true
        self.keepStreamedThumbnails = ud.object(forKey: Self.kKeepStreamedThumbs) != nil ? ud.bool(forKey: Self.kKeepStreamedThumbs) : true
        self.saveHDThumbnails = ud.object(forKey: Self.kSaveHDThumbnails) != nil ? ud.bool(forKey: Self.kSaveHDThumbnails) : true
        self.autoCopyOnFavorite = ud.object(forKey: Self.kAutoCopyOnFavorite) != nil ? ud.bool(forKey: Self.kAutoCopyOnFavorite) : true
        self.autoCopyPreferRAW = ud.object(forKey: Self.kAutoCopyPreferRAW) != nil ? ud.bool(forKey: Self.kAutoCopyPreferRAW) : false
        self.liveAutoSync = ud.object(forKey: Self.kLiveAutoSync) != nil ? ud.bool(forKey: Self.kLiveAutoSync) : true

        // Load persistent offline library immediately on startup (0 network needed!)
        reloadLibraryFromDB()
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

    private func reloadLibraryFromDB() {
        let loadedAssets = db.loadAllAssets()
        self.allAssets = loadedAssets
        self.assetByHash = Dictionary(loadedAssets.map { ($0.assetHash, $0) }, uniquingKeysWith: { a, _ in a })
        self.collections = db.loadCollections()
        rebuildDisplaySnapshots()
    }

    private func rebuildDisplaySnapshots() {
        let newAllDisplay: [LibraryAsset]
        if connectionState.isConnected {
            var list: [LibraryAsset] = []
            list.reserveCapacity(liveRefsByHash.count)
            for (hash, refs) in liveRefsByHash {
                let matchesSlot: Bool
                switch slotFilter {
                case .all: matchesSlot = !refs.isEmpty
                case .sd1: matchesSlot = refs.contains(where: { $0.slotIndex == 0 })
                case .sd2: matchesSlot = refs.contains(where: { $0.slotIndex == 1 })
                }
                guard matchesSlot, let asset = assetByHash[hash] else { continue }
                list.append(asset)
            }
            list.sort(by: LibraryAsset.compareCaptureDesc)
            newAllDisplay = list
        } else {
            newAllDisplay = allAssets.filter { asset in
                if asset.isLocallyAvailable || asset.isFavorited || asset.collectionCount > 0 {
                    return true
                }
                return asset.hasPersistentThumb && asset.cameraStatus != .deletedOnCamera
            }
        }

        let newDownloadedBase = allAssets.filter { $0.isLocallyAvailable }
        let newDownloaded: [LibraryAsset]
        switch downloadedFilter {
        case .all:
            newDownloaded = newDownloadedBase
        case .inPhotos:
            newDownloaded = newDownloadedBase.filter { $0.downloadedToPhotos }
        case .inApp:
            newDownloaded = newDownloadedBase.filter { $0.vaultCopyState == .ready && $0.vaultRelPath != nil }
        case .rawAndVideo:
            newDownloaded = newDownloadedBase.filter { $0.mediaType.hasRAW || $0.mediaType.isVideo }
        }

        let newAllGroups = Self.makeDateGroups(for: newAllDisplay)
        let newDownloadedGroups = Self.makeDateGroups(for: newDownloaded)

        if allPhotosDisplayAssets != newAllDisplay {
            allPhotosDisplayAssets = newAllDisplay
        }
        if allPhotosDateGroups != newAllGroups {
            allPhotosDateGroups = newAllGroups
        }
        if downloadedAssets != newDownloaded {
            downloadedAssets = newDownloaded
        }
        if downloadedDateGroups != newDownloadedGroups {
            downloadedDateGroups = newDownloadedGroups
        }
    }

    private static func makeDateGroups(for assets: [LibraryAsset]) -> [PhotoDateGroup] {
        guard !assets.isEmpty else { return [] }
        var order: [String] = []
        var dict: [String: [LibraryAsset]] = [:]
        for a in assets {
            let key = dayHeaderFmt.string(from: a.captureDate)
            if dict[key] == nil {
                order.append(key)
                dict[key] = []
            }
            dict[key]?.append(a)
        }
        return order.map { PhotoDateGroup(dateTitle: $0, items: dict[$0] ?? []) }
    }

    private func handleUnexpectedDisconnect() {
        guard connectionState.isConnected else { return }
        catalogGeneration &+= 1
        backgroundCopyGen &+= 1
        activePreviewTask?.cancel()
        downloadJobTask?.cancel()
        backgroundCopyTask?.cancel()
        backgroundCopyTask = nil
        activeBackgroundCopyHash = nil
        backgroundCopyProgress = 0
        thumbFlushTask?.cancel()
        thumbFlushTask = nil
        pendingThumbHashes.removeAll()
        pendingThumbHashSet.removeAll()
        streamingKey = nil
        isPrefetchingPreview = false
        liveSyncTask?.cancel()
        liveSyncTask = nil
        lastSeenChangeSeq = nil
        emptyLiveRecheckRemaining = 0
        latestArrivedAssetHash = nil
        cameraSupportsLiveSync = false
        cameraSupportsDelete = false
        liveRefsByHash.removeAll()
        connectionState = .disconnected
        reloadLibraryFromDB()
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
        let targetBytes = 6 * 1024 * 1024
        while thumbTotalBytes > targetBytes, !thumbLRUOrder.isEmpty {
            let oldest = thumbLRUOrder.removeFirst()
            thumbnails.removeValue(forKey: oldest)
            if let cost = thumbByteCosts.removeValue(forKey: oldest) {
                thumbTotalBytes = max(0, thumbTotalBytes - cost)
            }
        }
    }

    private static func approxImageByteCost(_ img: UIImage) -> Int {
        if let cg = img.cgImage {
            return max(1024, cg.bytesPerRow * cg.height)
        }
        let pxW = Int(ceil(img.size.width * img.scale))
        let pxH = Int(ceil(img.size.height * img.scale))
        return max(1024, pxW * pxH * 4)
    }

    private func putThumbnail(_ img: UIImage, for hash: String) {
        putThumbnails([(hash, img)])
    }

    private func putThumbnails(_ pairs: [(String, UIImage)]) {
        guard !pairs.isEmpty else { return }
        var next = thumbnails
        for (hash, img) in pairs {
            let newCost = Self.approxImageByteCost(img)
            if let oldCost = thumbByteCosts[hash] {
                thumbTotalBytes = max(0, thumbTotalBytes - oldCost)
            }
            next[hash] = img
            thumbByteCosts[hash] = newCost
            thumbTotalBytes += newCost
            if let existing = thumbLRUOrder.firstIndex(of: hash) {
                thumbLRUOrder.remove(at: existing)
            }
            thumbLRUOrder.append(hash)
        }
        while thumbTotalBytes > Self.maxInMemoryThumbBytes, thumbLRUOrder.count > 1 {
            let oldest = thumbLRUOrder.removeFirst()
            next.removeValue(forKey: oldest)
            if let cost = thumbByteCosts.removeValue(forKey: oldest) {
                thumbTotalBytes = max(0, thumbTotalBytes - cost)
            }
        }
        thumbnails = next
    }

    private func removeThumbnailFromMemory(for hash: String) {
        thumbnails.removeValue(forKey: hash)
        thumbLRUOrder.removeAll { $0 == hash }
        if let cost = thumbByteCosts.removeValue(forKey: hash) {
            thumbTotalBytes = max(0, thumbTotalBytes - cost)
        }
    }

    private func prunePreviews(keeping keepKeys: Set<String>) {
        guard previewImages.count > keepKeys.count else { return }
        for k in Array(previewImages.keys) where !keepKeys.contains(k) {
            previewImages.removeValue(forKey: k)
        }
    }

    // MARK: - Live Reference & Filtered Views

    func liveRef(for assetHash: String, preferredSlot: GallerySlotFilter? = nil) -> LiveCameraRef? {
        guard let refs = liveRefsByHash[assetHash], !refs.isEmpty else { return nil }
        let filter = preferredSlot ?? slotFilter
        switch filter {
        case .sd1: return refs.first(where: { $0.slotIndex == 0 })
        case .sd2: return refs.first(where: { $0.slotIndex == 1 })
        case .all: return refs.first
        }
    }

    func isAssetLiveOnCamera(_ assetHash: String) -> Bool {
        guard connectionState.isConnected else { return false }
        return !(liveRefsByHash[assetHash]?.isEmpty ?? true)
    }

    var hasBothSlots: Bool {
        var hasSD1 = false
        var hasSD2 = false
        for refs in liveRefsByHash.values {
            for r in refs {
                if r.slotIndex == 0 { hasSD1 = true } else { hasSD2 = true }
                if hasSD1 && hasSD2 { return true }
            }
        }
        return false
    }

    /// Locally preserved assets whose camera originals were confirmed deleted.
    var cameraDeletedLocalAssets: [LibraryAsset] {
        allAssets.filter {
            $0.cameraStatus == .deletedOnCamera && ($0.isLocallyAvailable || $0.isFavorited || $0.collectionCount > 0)
        }
    }

    /// Offline-favorited / collection assets queued to auto-copy once camera reconnects.
    var pendingAutoCopyAssets: [LibraryAsset] {
        allAssets.filter { $0.vaultCopyState == .queued || $0.vaultCopyState == .downloading }
    }

    var pendingAutoCopyCount: Int {
        pendingAutoCopyAssets.count
    }

    func asset(for hash: String) -> LibraryAsset? {
        assetByHash[hash]
    }

    func assets(inCollection collectionID: String) -> [LibraryAsset] {
        guard let col = collections.first(where: { $0.id == collectionID }) else { return [] }
        let orderedHashes = db.loadCollectionAssetHashes(collectionID: collectionID, sortMode: col.sortMode)
        var out: [LibraryAsset] = []
        out.reserveCapacity(orderedHashes.count)
        for h in orderedHashes {
            if let a = assetByHash[h] { out.append(a) }
        }
        return out
    }

    func coverAssetHash(for collection: PhotoCollection) -> String? {
        if let explicit = collection.coverAssetHash, assetByHash[explicit] != nil {
            return explicit
        }
        let ordered = db.loadCollectionAssetHashes(collectionID: collection.id, sortMode: .addedDesc)
        return ordered.first
    }

    func collectionIDs(for assetHash: String) -> Set<String> {
        db.loadCollectionsForAsset(assetHash: assetHash)
    }

    // MARK: - Discovery & Connection

    static func isCameraAPHost(_ host: String) -> Bool {
        host == GalleryProtocol.defaultAPHost || host.hasPrefix("192.168.54.")
    }

    func discoverCameras(silent: Bool = false) {
        guard !isDiscovering else { return }
        isDiscovering = true
        let wasConnected = connectionState.isConnected
        if !wasConnected && !silent { connectionState = .discovering }
        var extraHosts: [String] = []
        let trimmedManual = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedManual.isEmpty { extraHosts.append(trimmedManual) }
        if let lanHost = lastLANHost, !lanHost.isEmpty, !extraHosts.contains(lanHost) {
            extraHosts.append(lanHost)
        }

        Task.detached(priority: .userInitiated) {
            let found = BUDPReceiver.discoverCameras(extraHosts: extraHosts, timeoutSec: 1.2)
            await MainActor.run {
                self.isDiscovering = false
                if !found.isEmpty || !silent {
                    self.discoveredCameras = found
                }
                if !self.connectionState.isConnected && self.connectionState == .discovering {
                    self.connectionState = .disconnected
                }
                // Auto-connect directly to the last camera when it is reachable on the local LAN.
                let isConnecting: Bool
                if case .connecting = self.connectionState { isConnecting = true } else { isConnecting = false }
                if !self.connectionState.isConnected,
                   !isConnecting,
                   !self.userManuallyDisconnected,
                   !BLEGeotagManager.shared.wifiJoinPhase.isBusy,
                   (self.lastLANHost != nil || self.lastLANName != nil) {
                    if let match = found.first(where: { cam in
                        guard !Self.isCameraAPHost(cam.host) else { return false }
                        if let lanHost = self.lastLANHost, !lanHost.isEmpty {
                            return cam.host == lanHost
                        }
                        if let lanName = self.lastLANName, !lanName.isEmpty, cam.name == lanName { return true }
                        return false
                    }) {
                        self.connect(to: match.host, port: match.tcpPort)
                    }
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
        Task {
            _ = await self.connectAndWait(to: host, port: port)
        }
    }

    @discardableResult
    func connectAndWait(to host: String, port: UInt16 = GalleryProtocol.defaultTCPPort) async -> Bool {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        userManuallyDisconnected = false
        manualHost = trimmed
        connectGeneration &+= 1
        let gen = connectGeneration
        connectionState = .connecting(trimmed)

        do {
            let info = try await client.connect(host: trimmed, port: port, preferHighSpeed: preferHighSpeed)
            // Serial ioQueue guarantees any newer connect/disconnect already owns or closed `client`.
            guard connectGeneration == gen else { return false }
            let resolvedModel = info.model.isEmpty ? "LUMIX DC-S5" : info.model
            if !Self.isCameraAPHost(trimmed) {
                lastLANHost = trimmed
                lastLANName = resolvedModel
                UserDefaults.standard.set(trimmed, forKey: Self.kLastLANHost)
                UserDefaults.standard.set(resolvedModel, forKey: Self.kLastLANName)
            }
            cameraSupportsDelete = info.supportsDelete
            cameraSupportsLiveSync = info.supportsLiveSync
            lastSeenChangeSeq = nil
            emptyLiveRecheckRemaining = 0
            connectionState = .connected(
                host: trimmed,
                model: resolvedModel,
                budp: info.supportsBUDP,
                highSpeed: info.isHighSpeed
            )
            BLEGeotagManager.shared.handleGalleryConnected()
            Task { [weak self] in
                guard let self, self.connectGeneration == gen else { return }
                await self.reloadCatalog(forceRescan: false, isUserRefresh: false)
                guard self.connectGeneration == gen else { return }
                self.startLiveSyncLoop()
            }
            return true
        } catch {
            guard connectGeneration == gen else { return false }
            connectionState = .failed(error.localizedDescription)
            return false
        }
    }

    func disconnect(userInitiated: Bool = true) {
        if userInitiated {
            userManuallyDisconnected = true
        }
        connectGeneration &+= 1
        catalogGeneration &+= 1
        backgroundCopyGen &+= 1
        activePreviewTask?.cancel()
        downloadJobTask?.cancel()
        backgroundCopyTask?.cancel()
        backgroundCopyTask = nil
        activeBackgroundCopyHash = nil
        backgroundCopyProgress = 0
        thumbFlushTask?.cancel()
        thumbFlushTask = nil
        pendingThumbHashes.removeAll()
        pendingThumbHashSet.removeAll()
        activeViewerKey = nil
        streamingKey = nil
        isPrefetchingPreview = false
        previewImages.removeAll()
        liveSyncTask?.cancel()
        liveSyncTask = nil
        lastSeenChangeSeq = nil
        emptyLiveRecheckRemaining = 0
        latestArrivedAssetHash = nil
        cameraSupportsLiveSync = false
        cameraSupportsDelete = false
        liveRefsByHash.removeAll()

        Task {
            await client.disconnect()
            db.markAllCameraStatusesOffline()
            reloadLibraryFromDB()
            connectionState = .disconnected
        }
    }

    @MainActor
    func setHighSpeedMode(_ enabled: Bool) {
        preferHighSpeed = enabled
        guard case .connected(let host, let model, let budp, _) = connectionState else { return }
        Task {
            do {
                let active = try await client.setHighSpeedPerf(enabled)
                connectionState = .connected(host: host, model: model, budp: budp, highSpeed: active)
            } catch {
                showBanner(error.localizedDescription)
            }
        }
    }

    @MainActor
    func toggleHighSpeedMode() {
        guard case .connected(_, _, _, let curFast) = connectionState else { return }
        setHighSpeedMode(!curFast)
    }

    // MARK: - Live Shoot-and-Sync Loop ("边拍边更新")

    func clearLatestArrivedHint() {
        latestArrivedAssetHash = nil
    }

    private func startLiveSyncLoop() {
        liveSyncTask?.cancel()
        guard cameraSupportsLiveSync else { return }
        liveSyncTask = Task {
            while !Task.isCancelled && connectionState.isConnected {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled, connectionState.isConnected else { break }

                // Skip polling while heavy transfers, scan, share, or delete own the link.
                // Note: Do NOT skip for `isFetchingThumbBatch` — `pollStatus()` is a 16-byte RPC that
                // completes in ~2 ms right after the current 24-thumb batch on `ioQueue`, so shooting
                // while grid thumbnails are still loading still triggers live sync immediately.
                if isDownloading || isDeletingFromCamera || isLoadingList ||
                    streamingKey != nil || activeBackgroundCopyHash != nil ||
                    isPreparingShareFile {
                    continue
                }
                do {
                    let st = try await client.pollStatus()
                    if lastSeenChangeSeq == nil {
                        lastSeenChangeSeq = st.changeSeq
                        continue
                    }
                    if liveAutoSync && st.changeSeq != lastSeenChangeSeq &&
                        !st.isShotSettling && !st.isScanActive && !st.isBusy {
                        let targetSeq = st.changeSeq
                        let outcome = await reloadCatalog(forceRescan: true, isUserRefresh: false, isLiveAutoUpdate: true)
                        // Only advance lastSeenChangeSeq after reload succeeds (transient BUSY/timeout retries cleanly!)
                        if outcome.succeeded {
                            lastSeenChangeSeq = targetSeq
                            if outcome.hadChanges {
                                emptyLiveRecheckRemaining = 0
                            } else {
                                // Shot notification can precede SD flush on RAW+JPG/burst: schedule up to 2 follow-up rescans.
                                emptyLiveRecheckRemaining = 2
                            }
                        }
                    } else if liveAutoSync && emptyLiveRecheckRemaining > 0 &&
                        !st.isShotSettling && !st.isScanActive && !st.isBusy {
                        emptyLiveRecheckRemaining -= 1
                        let outcome = await reloadCatalog(forceRescan: true, isUserRefresh: false, isLiveAutoUpdate: true)
                        if outcome.succeeded && outcome.hadChanges {
                            emptyLiveRecheckRemaining = 0
                        }
                    }
                } catch {
                    // Transient timeout/busy: retry cleanly next cycle
                }
            }
        }
    }

    // MARK: - Catalog Loading & Reconciliation

    @discardableResult
    func reloadCatalog(
        forceRescan: Bool,
        isUserRefresh: Bool = true,
        isLiveAutoUpdate: Bool = false,
        lang: AppLanguage = .system
    ) async -> (succeeded: Bool, hadChanges: Bool) {
        guard client.isConnected else { return (false, false) }
        if isUserRefresh { emptyLiveRecheckRemaining = 0 }
        isLoadingList = true
        defer { isLoadingList = false }

        catalogGeneration &+= 1
        let gen = catalogGeneration
        thumbFlushTask?.cancel()
        thumbFlushTask = nil
        pendingThumbHashes.removeAll()
        pendingThumbHashSet.removeAll()
        if isFetchingThumbBatch {
            client.cancelActiveTransfer()
        }

        let hadLiveCatalog = !liveRefsByHash.isEmpty

        do {
            let fetched = try await client.listItems(slot: .all, forceRescan: forceRescan)
            guard catalogGeneration == gen else { return (false, false) }

            var scannedSlots: Set<Int> = []
            for it in fetched {
                scannedSlots.insert(it.slotIndex)
            }
            // P2-10: In galios.c:1132-1133, GAL_CAP_SD1/SD2 are set strictly when live_count > 0 (not static flags).
            if let hello = client.helloInfo {
                if (hello.capabilities & GalleryProtocol.Capabilities.sd1.rawValue) != 0 {
                    scannedSlots.insert(0)
                }
                if (hello.capabilities & GalleryProtocol.Capabilities.sd2.rawValue) != 0 {
                    scannedSlots.insert(1)
                }
            }
            if scannedSlots.isEmpty { scannedSlots = [0, 1] }

            let cameraID: String
            if case .connected(_, let model, _, _) = connectionState {
                cameraID = model
            } else {
                cameraID = "LUMIX DC-S5"
            }

            let rec = db.reconcileCatalog(liveItems: fetched, scannedSlots: scannedSlots, cameraID: cameraID)

            // P1-3: Apply canonical alias map (cameraHash -> canonical assetHash) when building liveRefsByHash
            var newLiveMap: [String: [LiveCameraRef]] = [:]
            for it in fetched {
                let rawHash = it.assetHash
                let canonicalHash = rec.hashAliases[rawHash] ?? rawHash
                let ref = LiveCameraRef(
                    objID: it.objID,
                    slotIndex: it.slotIndex,
                    mediaType: it.mediaType,
                    jpgSize: it.jpgSize,
                    rawSize: it.rawSize,
                    isProtected: it.isProtected,
                    item: it
                )
                newLiveMap[canonicalHash, default: []].append(ref)
            }
            self.liveRefsByHash = newLiveMap
            if !hasBothSlots { slotFilter = .all }

            reloadLibraryFromDB()

            // P2-16: Sync lastSeenChangeSeq after manual/initial reload to avoid one redundant rescan
            if cameraSupportsLiveSync && !isLiveAutoUpdate {
                if let st = try? await client.pollStatus(), catalogGeneration == gen {
                    lastSeenChangeSeq = st.changeSeq
                }
            }

            // Subtle, helpful reconciliation feedback
            if rec.differentCardDetected {
                showBanner(lang.t(
                    "Different card detected · Saved & favorited photos stay safe on iPhone",
                    "检测到更换了存储卡 · 已下载和收藏的照片仍安全保留在手机中"
                ))
            } else if isLiveAutoUpdate && !rec.addedHashes.isEmpty {
                let addedAssets = rec.addedHashes.compactMap { assetByHash[$0] }.sorted(by: LibraryAsset.compareCaptureDesc)
                if let newest = addedAssets.first {
                    let newHash = newest.assetHash
                    latestArrivedAssetHash = newHash
                    Task {
                        try? await Task.sleep(nanoseconds: 6_000_000_000)
                        if self.latestArrivedAssetHash == newHash {
                            self.latestArrivedAssetHash = nil
                        }
                    }
                    if addedAssets.count == 1 {
                        showBanner(lang.t(
                            "New photo · \(newest.primaryFileName)",
                            "新拍照片 · \(newest.primaryFileName)"
                        ))
                    } else {
                        showBanner(lang.t(
                            "\(addedAssets.count) new photos",
                            "新增 \(addedAssets.count) 张照片"
                        ))
                    }
                    // Immediately fetch thumbnails for newly captured photos
                    for a in addedAssets.prefix(12) {
                        requestThumbnailIfNeeded(for: a)
                    }
                }
            } else if isLiveAutoUpdate && rec.addedHashes.isEmpty && !rec.deletedHashes.isEmpty {
                showBanner(lang.t(
                    "\(rec.deletedHashes.count) photo(s) deleted on camera",
                    "相机端已删除 \(rec.deletedHashes.count) 张照片"
                ))
            } else if isUserRefresh && hadLiveCatalog && !rec.addedHashes.isEmpty {
                showBanner(lang.t(
                    "\(rec.addedHashes.count) new photo(s) found",
                    "发现 \(rec.addedHashes.count) 张新照片"
                ))
            } else if isUserRefresh && hadLiveCatalog && !rec.deletedHashes.isEmpty {
                showBanner(lang.t(
                    "\(rec.deletedHashes.count) photo(s) removed on camera",
                    "检测到相机已删除 \(rec.deletedHashes.count) 张照片"
                ))
            }

            // Enqueue any offline-favorited items now present on the camera
            if !rec.pendingAutoCopyHashes.isEmpty {
                for h in rec.pendingAutoCopyHashes where !backgroundCopyQueue.contains(h) {
                    backgroundCopyQueue.append(h)
                }
                pumpBackgroundCopyQueue()
            }

            // Warm top viewport thumbnails off-main & trigger live fetch for any new shots
            let sample = Array(allPhotosDisplayAssets.prefix(36))
            Task.detached(priority: .userInitiated) {
                var warmThumbs: [(String, UIImage)] = []
                var warmMeta: [String: PhotoExifMetadata] = [:]
                for a in sample {
                    let h = a.assetHash
                    if let img = GalleryImageCache.shared.thumbnail(for: h) {
                        warmThumbs.append((h, img))
                    }
                    if let m = LibraryDatabase.shared.loadExif(assetHash: h) ?? GalleryImageCache.shared.metadata(for: h) {
                        warmMeta[h] = m
                    }
                }
                let finalThumbs = warmThumbs
                let finalMeta = warmMeta
                await MainActor.run {
                    guard self.catalogGeneration == gen else { return }
                    let missingThumbs = finalThumbs.filter { self.thumbnails[$0.0] == nil }
                    if !missingThumbs.isEmpty {
                        self.putThumbnails(missingThumbs)
                    }
                    for (k, v) in finalMeta where self.metadataByKey[k] == nil {
                        self.metadataByKey[k] = v
                    }
                    for a in sample.prefix(18) where self.thumbnails[a.assetHash] == nil {
                        self.requestThumbnailIfNeeded(for: a)
                    }
                }
            }
            refreshCacheSize()
            let hadChanges = !rec.addedHashes.isEmpty || !rec.deletedHashes.isEmpty
            return (true, hadChanges)
        } catch {
            if !isLiveAutoUpdate {
                showBanner(error.localizedDescription)
            }
            return (false, false)
        }
    }

    // MARK: - Thumbnail Engine (Persistent Vault + Optional Off + Photos Fallback + BUDP Batch)

    func requestThumbnailIfNeeded(for asset: LibraryAsset) {
        let h = asset.assetHash
        if thumbnails[h] != nil { return }
        if let mem = cache.memoryThumbnail(for: h) {
            putThumbnail(mem, for: h)
            return
        }
        guard !pendingThumbHashSet.contains(h) else { return }
        pendingThumbHashSet.insert(h)
        let gen = catalogGeneration
        let vaultRel = asset.vaultRelPath
        let isVideo = asset.mediaType.isVideo
        let phID = asset.phAssetLocalID
        let persistFlag = keepStreamedThumbnails

        Task.detached(priority: .userInitiated) {
            // 1. Check persistent streamed thumbnail vault (or legacy Caches fallback)
            if let disk = GalleryImageCache.shared.thumbnail(for: h) {
                await MainActor.run {
                    self.putThumbnail(disk, for: h)
                    self.pendingThumbHashSet.remove(h)
                }
                return
            }
            // 2. Check App Private Vault original (offline instant thumb for favorited/copied assets)
            if let vaultRel, let vaultImg = LocalMediaVault.shared.loadVaultThumbnail(relPath: vaultRel, isVideo: isVideo, maxPixel: 360) {
                await MainActor.run {
                    self.putThumbnail(vaultImg, for: h)
                    self.pendingThumbHashSet.remove(h)
                }
                return
            }
            // 3. Check Apple Photos asset (offline instant thumb for downloaded assets)
            if let phID, let phImg = await LocalMediaVault.shared.loadImageFromPhotos(
                localIdentifier: phID,
                targetSize: CGSize(width: 360, height: 360),
                deliveryMode: .fastFormat
            ) {
                if persistFlag, let jpg = phImg.jpegData(compressionQuality: 0.72) {
                    LocalMediaVault.shared.storePersistentThumb(data: jpg, for: h)
                    LibraryDatabase.shared.markPersistentThumb(assetHash: h, hasThumb: true)
                }
                await MainActor.run {
                    self.putThumbnail(phImg, for: h)
                    self.pendingThumbHashSet.remove(h)
                }
                return
            }
            // 4. Fetch live from camera via coalesced BUDP batch
            await MainActor.run {
                guard self.client.isConnected, self.catalogGeneration == gen, self.liveRef(for: h) != nil else {
                    self.pendingThumbHashSet.remove(h)
                    return
                }
                self.pendingThumbHashes.append(h)
                if self.pendingThumbHashes.count > Self.maxPendingThumbQueue {
                    let dropCount = self.pendingThumbHashes.count - Self.maxPendingThumbQueue
                    for dropped in self.pendingThumbHashes.prefix(dropCount) {
                        self.pendingThumbHashSet.remove(dropped)
                    }
                    self.pendingThumbHashes.removeFirst(dropCount)
                }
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

        while !pendingThumbHashes.isEmpty && client.isConnected {
            // Yield link completely to full-screen viewer, manual download, delete, share, catalog scan, or auto-copy
            if activeViewerKey != nil || streamingKey != nil || isDownloading ||
                isDeletingFromCamera || isLoadingList || activeBackgroundCopyHash != nil || isPreparingShareFile {
                try? await Task.sleep(nanoseconds: 150_000_000)
                continue
            }
            let gen = catalogGeneration
            let batchCount = min(GalleryProtocol.thumbBatchMax, pendingThumbHashes.count)
            // Prioritize newest visible cells during fast scrolling
            let batchHashes = Array(pendingThumbHashes.suffix(batchCount))
            pendingThumbHashes.removeLast(batchCount)
            for h in batchHashes { pendingThumbHashSet.remove(h) }

            var hashByObjID: [UInt32: String] = [:]
            var batchIDs: [UInt32] = []
            for h in batchHashes {
                if thumbnails[h] == nil, let ref = liveRef(for: h) {
                    batchIDs.append(ref.objID)
                    hashByObjID[ref.objID] = h
                }
            }
            guard !batchIDs.isEmpty else { continue }

            do {
                let (decoded, speed) = try await client.fetchThumbBatch(objIDs: batchIDs)
                guard catalogGeneration == gen else { break }
                if speed > 0 && abs(speed - lastSpeedMBps) >= 0.2 {
                    lastSpeedMBps = speed
                }
                var batchPairs: [(String, UIImage)] = []
                batchPairs.reserveCapacity(decoded.count)
                for (oid, jpegData) in decoded {
                    guard let h = hashByObjID[oid] else { continue }
                    let asset = assetByHash[h]
                    let mustKeep = keepStreamedThumbnails
                        || (asset?.isLocallyAvailable == true)
                        || (asset?.isFavorited == true)
                        || ((asset?.collectionCount ?? 0) > 0)
                    if let img = cache.storeThumbnail(data: jpegData, for: h, persistToVault: mustKeep) {
                        batchPairs.append((h, img))
                        if mustKeep {
                            db.markPersistentThumb(assetHash: h, hasThumb: true)
                            assetByHash[h]?.hasPersistentThumb = true
                            if let idx = allAssets.firstIndex(where: { $0.assetHash == h }) {
                                allAssets[idx].hasPersistentThumb = true
                            }
                        }
                    }
                }
                if !batchPairs.isEmpty {
                    putThumbnails(batchPairs)
                }
            } catch {
                if catalogGeneration == gen && client.isConnected {
                    for h in batchHashes where thumbnails[h] == nil && !pendingThumbHashSet.contains(h) {
                        pendingThumbHashSet.insert(h)
                        pendingThumbHashes.append(h)
                    }
                }
                if activeViewerKey == nil && client.isConnected && !pendingThumbHashes.isEmpty && !isDeletingFromCamera {
                    continue
                }
                break
            }
        }
    }

    // MARK: - Unified Online + Offline Viewer Pipeline

    func openViewerAsset(_ asset: LibraryAsset, in list: [LibraryAsset]) {
        viewerGeneration &+= 1
        let gen = viewerGeneration
        let hash = asset.assetHash
        activeViewerKey = hash
        activePreviewTask?.cancel()
        isPrefetchingPreview = false
        cache.touchInMemoryJPEG(for: hash)

        // Preempt background tasks immediately so viewer gets 100% bandwidth (never cancel an active manual download or share!)
        if !isDownloading && !isPreparingShareFile &&
            (isFetchingThumbBatch || streamingKey != nil || isPrefetchingPreview || activeBackgroundCopyHash != nil) {
            client.cancelActiveTransfer()
            streamingKey = nil
            isPrefetchingPreview = false
        }

        // Strict sliding-window RAM cap: keep ONLY [prev, current, next]
        var keepKeys: Set<String> = [hash]
        var neighbors: [LibraryAsset] = []
        if let idx = list.firstIndex(where: { $0.assetHash == hash }) {
            if idx + 1 < list.count {
                keepKeys.insert(list[idx + 1].assetHash)
                neighbors.append(list[idx + 1])
            }
            if idx > 0 {
                keepKeys.insert(list[idx - 1].assetHash)
                neighbors.append(list[idx - 1])
            }
        }
        prunePreviews(keeping: keepKeys)

        activePreviewTask = Task {
            // Step 1: Metadata (RAM -> SQLite -> live camera if online)
            await loadMetadataOrdered(for: asset)
            guard !Task.isCancelled, viewerGeneration == gen else { return }

            // Step 2: Resolve crisp image for the opened photo (RAM -> App Vault -> Apple Photos -> Pinned/Ephemeral Cache -> Live BUDP)
            if previewImages[hash] == nil {
                if let localImg = await resolveOfflineHighResImage(for: asset) {
                    guard !Task.isCancelled, viewerGeneration == gen else { return }
                    previewImages[hash] = localImg
                    streamingKey = nil
                    streamingProgress = 1.0
                } else if client.isConnected, !isDownloading, !isPreparingShareFile, let ref = liveRef(for: hash) {
                    streamingKey = hash
                    streamingProgress = 0.02
                    await streamPreviewInternal(assetHash: hash, objID: ref.objID, generation: gen, isPrefetch: false)
                }
            }

            // Step 3: Deterministic neighbor prefetch — ONLY [next, prev] relative to the opened photo
            guard !Task.isCancelled, viewerGeneration == gen, !neighbors.isEmpty else { return }
            try? await Task.sleep(nanoseconds: 180_000_000)

            for nb in neighbors {
                guard !Task.isCancelled, viewerGeneration == gen, !isDownloading, !isDeletingFromCamera, !isPreparingShareFile else { return }

                await loadMetadataOrdered(for: nb)
                guard !Task.isCancelled, viewerGeneration == gen else { return }

                let nbHash = nb.assetHash
                if previewImages[nbHash] == nil {
                    if let localNb = await resolveOfflineHighResImage(for: nb) {
                        guard !Task.isCancelled, viewerGeneration == gen else { return }
                        previewImages[nbHash] = localNb
                    } else if client.isConnected, !isDownloading, !isDeletingFromCamera, !isPreparingShareFile, let nbRef = liveRef(for: nbHash) {
                        guard self.viewerGeneration == gen else { return }
                        isPrefetchingPreview = true
                        await streamPreviewInternal(assetHash: nbHash, objID: nbRef.objID, generation: gen, isPrefetch: true)
                        if self.viewerGeneration == gen {
                            self.isPrefetchingPreview = false
                        }
                    }
                }
            }
            // Keep the actively viewed photo as MRU in the 100 MiB RAM-only JPG LRU.
            guard self.viewerGeneration == gen else { return }
            cache.touchInMemoryJPEG(for: hash)
        }
    }

    private func resolveOfflineHighResImage(for asset: LibraryAsset) async -> UIImage? {
        let h = asset.assetHash
        let vaultRel = asset.vaultRelPath
        let isVideo = asset.mediaType.isVideo
        let phID = asset.phAssetLocalID

        // Priority A: App Private Vault original (full crisp local copy)
        if let vaultRel {
            let img = await Task.detached(priority: .userInitiated) {
                LocalMediaVault.shared.loadVaultPreview(relPath: vaultRel, isVideo: isVideo, maxPixel: 2200)
            }.value
            if let img { return img }
        }
        // Priority B: Apple Photos saved asset (zero-redundancy!)
        if let phID {
            let img = await vault.loadImageFromPhotos(
                localIdentifier: phID,
                targetSize: CGSize(width: 2200, height: 2200),
                deliveryMode: .highQualityFormat
            )
            if let img { return img }
        }
        // Priority C: Persistent HD 1620×1080 thumb -> Pinned preview -> Ephemeral 512 MB LRU preview cache -> RAM-only full JPG LRU
        return await Task.detached(priority: .userInitiated) {
            if let img = LocalMediaVault.shared.loadPersistentHDThumb(for: h, maxPixel: GalleryImageCache.hdMaxPixelSize)
                ?? LocalMediaVault.shared.loadPinnedPreview(for: h, maxPixel: GalleryImageCache.hdMaxPixelSize)
                ?? GalleryImageCache.shared.preview(for: h) {
                return img
            }
            if let fullJPEG = GalleryImageCache.shared.inMemoryJPEG(for: h) {
                return GalleryImageCache.decodeImage(from: fullJPEG, maxPixel: GalleryImageCache.hdMaxPixelSize)
            }
            return nil
        }.value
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
        previewImages.removeAll(keepingCapacity: false)

        if !pendingThumbHashes.isEmpty && client.isConnected && !isFetchingThumbBatch {
            Task { await self.flushPendingThumbnailBatches() }
        }
        if !backgroundCopyQueue.isEmpty && client.isConnected {
            pumpBackgroundCopyQueue()
        }
    }

    private func streamPreviewInternal(assetHash: String, objID: UInt32, generation gen: UInt64, isPrefetch: Bool) async {
        do {
            // Whole-image reveal: emitPrefixData = false so partial scanlines are never rendered mid-transfer.
            let (jpegData, speed, deliveredKind, expectedSize) = try await client.streamAsset(
                objID: objID,
                kind: .preview,
                emitPrefixData: false,
                onStreamUpdate: { [weak self] _, received, total, speedMBps in
                    guard let self else { return }
                    let frac = total > 0 ? min(0.99, Double(received) / Double(total)) : 0
                    Task { @MainActor in
                        if !isPrefetch && self.viewerGeneration == gen && self.activeViewerKey == assetHash {
                            self.streamingProgress = frac
                            if speedMBps > 0 { self.lastSpeedMBps = speedMBps }
                        }
                    }
                }
            )

            guard viewerGeneration == gen else { return }
            if speed > 0 { lastSpeedMBps = speed }

            let asset = assetByHash[assetHash]
            // Retain complete received full JPG only (never store downscaled .preview or .thumb as full-res JPG).
            if let asset, !asset.mediaType.isVideo,
               !jpegData.isEmpty, jpegData.count == expectedSize {
                let isFullDownloadableJPEG = (deliveredKind == .fullJPG)
                    && (!asset.mediaType.hasJPEG || (asset.jpgSize > 0 && UInt64(jpegData.count) == asset.jpgSize))
                if isFullDownloadableJPEG {
                    cache.storeInMemoryJPEG(jpegData, for: assetHash)
                }
            }

            let shouldPersistHD = (saveHDThumbnails && keepStreamedThumbnails)
                || (asset?.isLocallyAvailable == true)
                || (asset?.isFavorited == true)
                || ((asset?.collectionCount ?? 0) > 0)

            let (finalImg, gridThumb, imgExif, didPersistHD): (UIImage?, UIImage?, PhotoExifMetadata?, Bool) = await withCheckedContinuation { cont in
                decodeQueue.async {
                    let encoded = GalleryImageCache.encodeHDImage(
                        from: jpegData,
                        maxPixel: GalleryImageCache.hdMaxPixelSize,
                        heicQuality: GalleryImageCache.hdHEICQuality
                    )
                    let exif = GalleryImageCache.extractExifFromImageData(jpegData, objID: objID)
                    let fullImg = encoded?.decodedImage
                        ?? GalleryImageCache.decodeImage(from: jpegData, maxPixel: GalleryImageCache.hdMaxPixelSize)
                    let thumbImg = GalleryImageCache.decodeImage(
                        from: encoded?.data ?? jpegData,
                        maxPixel: 360
                    )
                    var persisted = false
                    if let encoded {
                        if shouldPersistHD {
                            LocalMediaVault.shared.storePersistentHDThumb(
                                data: encoded.data,
                                isHEIC: encoded.isHEIC,
                                for: assetHash
                            )
                            LibraryDatabase.shared.markPersistentThumb(assetHash: assetHash, hasThumb: true)
                            if let thumbImg {
                                GalleryImageCache.shared.cacheDecodedThumbnail(thumbImg, for: assetHash)
                            }
                            persisted = true
                        } else {
                            GalleryImageCache.shared.storePreviewEncoded(
                                encoded.data,
                                isHEIC: encoded.isHEIC,
                                decodedImage: fullImg,
                                for: assetHash
                            )
                        }
                    }
                    cont.resume(returning: (fullImg, thumbImg, exif, persisted))
                }
            }

            guard viewerGeneration == gen else { return }
            if let finalImg {
                previewImages[assetHash] = finalImg
            }
            if let gridThumb {
                putThumbnail(gridThumb, for: assetHash)
            }
            if didPersistHD {
                assetByHash[assetHash]?.hasPersistentThumb = true
                if let idx = allAssets.firstIndex(where: { $0.assetHash == assetHash }), !allAssets[idx].hasPersistentThumb {
                    allAssets[idx].hasPersistentThumb = true
                    if !connectionState.isConnected {
                        rebuildDisplaySnapshots()
                    }
                }
                refreshCacheSize()
            }
            if let imgExif {
                let merged = metadataByKey[assetHash]?.merged(with: imgExif) ?? imgExif
                metadataByKey[assetHash] = merged
                db.upsertAssetMetadata(assetHash: assetHash, exif: merged)
                cache.storeMetadata(merged, for: assetHash)
            }
            if !isPrefetch && activeViewerKey == assetHash {
                streamingKey = nil
                streamingProgress = 1.0
            }
        } catch {
            if !isPrefetch && viewerGeneration == gen && activeViewerKey == assetHash {
                streamingKey = nil
                if case GalleryClientError.cancelled = error {
                } else if case BUDPError.cancelled = error {
                } else {
                    showBanner(error.localizedDescription)
                }
            }
        }
    }

    // MARK: - EXIF & GPS Metadata

    private func loadMetadataOrdered(for asset: LibraryAsset) async {
        let h = asset.assetHash
        if metadataByKey[h] != nil { return }

        let cachedMeta: PhotoExifMetadata? = await Task.detached(priority: .userInitiated) {
            LibraryDatabase.shared.loadExif(assetHash: h) ?? GalleryImageCache.shared.metadata(for: h)
        }.value
        if let cachedMeta {
            metadataByKey[h] = cachedMeta
            return
        }
        guard client.isConnected, let ref = liveRef(for: h) else { return }
        do {
            let meta = try await client.fetchMetadata(objID: ref.objID)
            let merged = metadataByKey[h]?.merged(with: meta) ?? meta
            metadataByKey[h] = merged
            db.upsertAssetMetadata(assetHash: h, exif: merged)
            cache.storeMetadata(merged, for: h)
            if merged.hasGPS, let idx = allAssets.firstIndex(where: { $0.assetHash == h }) {
                allAssets[idx].hasGPS = true
                assetByHash[h]?.hasGPS = true
                rebuildDisplaySnapshots()
            }
        } catch {
            // Enriched from ImageIO once preview finishes
        }
    }

    // MARK: - Favorites, Collections & Yielding Background Auto-Copy (App Vault ONLY!)

    @discardableResult
    func toggleFavorite(for asset: LibraryAsset) -> Bool {
        let h = asset.assetHash
        let nowFav = db.toggleFavorite(assetHash: h)
        reloadLibraryFromDB()

        if nowFav {
            maybeEnqueueAutoCopy(for: [h])
        } else {
            cancelQueuedCopyIfUnreferenced(assetHash: h)
        }
        return nowFav
    }

    func createCollection(title: String) -> PhotoCollection {
        let col = db.createCollection(title: title)
        collections = db.loadCollections()
        return col
    }

    func renameCollection(id: String, title: String) {
        db.renameCollection(id: id, title: title)
        collections = db.loadCollections()
    }

    func deleteCollection(id: String) {
        db.deleteCollection(id: id)
        reloadLibraryFromDB()
        // P0-1: Trim newly unreferenced hashes from in-memory auto-copy queue
        backgroundCopyQueue.removeAll { h in
            guard let a = assetByHash[h] else { return true }
            return a.isLocallyAvailable || !(a.isFavorited || a.collectionCount > 0)
        }
    }

    func updateCollectionSort(id: String, mode: CollectionSortMode) {
        db.updateCollectionSort(id: id, mode: mode)
        collections = db.loadCollections()
    }

    func setCollectionCover(id: String, assetHash: String?) {
        db.setCollectionCover(id: id, assetHash: assetHash)
        collections = db.loadCollections()
    }

    func reorderCollectionItem(collectionID: String, assetHash: String, newRank: Double) {
        db.reorderCollectionItem(collectionID: collectionID, assetHash: assetHash, newRank: newRank)
    }

    func addAssets(_ assetsToAdd: [LibraryAsset], toCollection collectionID: String, lang: AppLanguage) {
        let hashes = assetsToAdd.map(\.assetHash)
        guard !hashes.isEmpty else { return }
        db.addAssets(hashes, toCollection: collectionID)
        reloadLibraryFromDB()
        maybeEnqueueAutoCopy(for: hashes)

        if let col = collections.first(where: { $0.id == collectionID }) {
            let queuedNote = autoCopyOnFavorite && assetsToAdd.contains(where: { !$0.isLocallyAvailable })
                ? (client.isConnected
                    ? lang.t(" · copying copy in app", " · 后台拷贝中")
                    : lang.t(" · queued for next connection", " · 将在连接相机后自动拷贝"))
                : ""
            showBanner(lang.t(
                "Added \(hashes.count) to \"\(col.displayTitle(in: lang))\"\(queuedNote)",
                "已加入「\(col.displayTitle(in: lang))」(\(hashes.count)张)\(queuedNote)"
            ))
        }
    }

    func removeAssets(_ hashes: [String], fromCollection collectionID: String) {
        db.removeAssets(hashes, fromCollection: collectionID)
        reloadLibraryFromDB()
        for h in hashes {
            cancelQueuedCopyIfUnreferenced(assetHash: h)
        }
    }

    func removeLocalVaultCopy(for asset: LibraryAsset) {
        if let rel = asset.vaultRelPath {
            vault.deleteVaultOriginal(relPath: rel)
        }
        db.updateVaultCopyState(assetHash: asset.assetHash, state: .none)
        reloadLibraryFromDB()
        refreshCacheSize()
    }

    private func hasReusableInMemoryJPEG(for asset: LibraryAsset) -> Bool {
        !asset.mediaType.isVideo && cache.hasInMemoryJPEG(for: asset.assetHash)
    }

    private func canFulfillAutoCopyFromMemory(_ asset: LibraryAsset) -> Bool {
        guard !asset.mediaType.isVideo else { return false }
        let wantRAW = autoCopyPreferRAW && asset.mediaType.hasRAW
        guard !wantRAW else { return false }
        return cache.hasInMemoryJPEG(for: asset.assetHash)
    }

    private func maybeEnqueueAutoCopy(for hashes: [String]) {
        guard autoCopyOnFavorite else { return }
        var enqueuedAny = false
        var canRunOfflineFromLRU = false
        for h in hashes {
            guard let a = assetByHash[h], !a.isLocallyAvailable, a.vaultCopyState != .downloading else { continue }
            db.updateVaultCopyState(assetHash: h, state: .queued)
            if !backgroundCopyQueue.contains(h) {
                backgroundCopyQueue.append(h)
            }
            if canFulfillAutoCopyFromMemory(a) {
                canRunOfflineFromLRU = true
            }
            enqueuedAny = true
        }
        if enqueuedAny {
            reloadLibraryFromDB()
            if client.isConnected || canRunOfflineFromLRU {
                pumpBackgroundCopyQueue()
            }
        }
    }

    private func cancelQueuedCopyIfUnreferenced(assetHash: String) {
        guard let a = assetByHash[assetHash], a.vaultCopyState == .queued,
              !a.isFavorited && a.collectionCount == 0 else { return }
        backgroundCopyQueue.removeAll { $0 == assetHash }
        db.updateVaultCopyState(assetHash: assetHash, state: .none)
        reloadLibraryFromDB()
    }

    private func reconcileStaleBackgroundCopy(
        hash: String,
        destURL: URL,
        gen: UInt64,
        allowRequeue: Bool
    ) {
        let isOwner = (self.backgroundCopyGen == gen)
        let curAsset = db.asset(for: hash)
        if curAsset == nil {
            try? FileManager.default.removeItem(at: destURL)
            if isOwner {
                activeBackgroundCopyHash = nil
                backgroundCopyProgress = 0
            }
            return
        }
        let orphanedDownloading = (self.activeBackgroundCopyHash != hash && curAsset?.vaultCopyState == .downloading)
        // P2-1: Never delete destURL, overwrite DB, or mutate queue if a newer generation owns this asset or it already reached `.ready`.
        guard isOwner || orphanedDownloading else { return }

        if curAsset?.vaultCopyState != .ready {
            try? FileManager.default.removeItem(at: destURL)
        }
        let stillEligible = curAsset.map { !$0.isLocallyAvailable && ($0.isFavorited || $0.collectionCount > 0) } ?? false
        let nextState: LocalCopyState
        if allowRequeue && stillEligible {
            nextState = .queued
        } else if !allowRequeue && stillEligible {
            nextState = .failed
        } else {
            nextState = .none
        }
        db.updateVaultCopyState(assetHash: hash, state: nextState)
        if isOwner && nextState == .queued && !backgroundCopyQueue.contains(hash) {
            backgroundCopyQueue.insert(hash, at: 0)
        }
        if isOwner {
            activeBackgroundCopyHash = nil
            backgroundCopyProgress = 0
        }
        reloadLibraryFromDB()
    }

    private func pumpBackgroundCopyQueue() {
        guard backgroundCopyTask == nil else { return }
        let hasMemQueued = backgroundCopyQueue.contains { h in
            guard let a = assetByHash[h] else { return false }
            return canFulfillAutoCopyFromMemory(a)
        }
        guard client.isConnected || hasMemQueued else { return }
        backgroundCopyGen &+= 1
        let gen = backgroundCopyGen
        backgroundCopyTask = Task {
            defer {
                // P1-5: Only clear shared worker state if this task is still the active generation
                if self.backgroundCopyGen == gen {
                    self.activeBackgroundCopyHash = nil
                    self.backgroundCopyProgress = 0
                    self.backgroundCopyTask = nil
                }
            }

            while !Task.isCancelled && self.backgroundCopyGen == gen {
                // Re-fill from DB if needed, clearing any stale ineligible `.queued` rows (P0-1)
                if backgroundCopyQueue.isEmpty {
                    var clearedAny = false
                    var dbQueued: [String] = []
                    for a in allAssets where a.vaultCopyState == .queued {
                        if a.isLocallyAvailable || !(a.isFavorited || a.collectionCount > 0) {
                            db.updateVaultCopyState(assetHash: a.assetHash, state: .none)
                            clearedAny = true
                        } else if canFulfillAutoCopyFromMemory(a) || (client.isConnected && liveRef(for: a.assetHash) != nil) {
                            dbQueued.append(a.assetHash)
                        }
                    }
                    if clearedAny { reloadLibraryFromDB() }
                    if dbQueued.isEmpty { break }
                    backgroundCopyQueue.append(contentsOf: dbQueued)
                }

                let isBlocked = (activeViewerKey != nil || streamingKey != nil || isDownloading ||
                    isDeletingFromCamera || isPreparingShareFile || !client.isConnected)
                let chosenIdx: Int?
                if isBlocked {
                    chosenIdx = backgroundCopyQueue.firstIndex { h in
                        guard let cand = assetByHash[h] else { return false }
                        return canFulfillAutoCopyFromMemory(cand)
                    }
                    if chosenIdx == nil {
                        if !client.isConnected { break }
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        continue
                    }
                } else {
                    chosenIdx = backgroundCopyQueue.indices.first
                }
                guard let pickIdx = chosenIdx else { continue }
                let hash = backgroundCopyQueue.remove(at: pickIdx)
                guard let asset = assetByHash[hash] else { continue }
                // P0-1: Clear ineligible `.queued` rows in SQLite so they never spin on @MainActor
                if asset.isLocallyAvailable || !(asset.isFavorited || asset.collectionCount > 0) {
                    if asset.vaultCopyState == .queued {
                        db.updateVaultCopyState(assetHash: hash, state: .none)
                        reloadLibraryFromDB()
                    }
                    continue
                }

                let wantRAW = autoCopyPreferRAW && asset.mediaType.hasRAW
                let kind: GalleryProtocol.AssetKind
                let ext: String
                let vKind: VaultMediaKind
                if asset.mediaType.isVideo {
                    kind = .fullRAW
                    ext = asset.mediaType == .mov ? "MOV" : "MP4"
                    vKind = .video
                } else if wantRAW {
                    kind = .fullRAW
                    ext = "RW2"
                    vKind = .raw
                } else {
                    kind = .fullJPG
                    ext = asset.mediaType.hasJPEG ? (asset.isHSP ? "HSP" : "JPG") : "JPG"
                    vKind = .jpg
                }

                let cachedMemJPEG: Data? = (kind == .fullJPG && !asset.mediaType.isVideo)
                    ? cache.inMemoryJPEG(for: hash)
                    : nil
                let liveCamRef = liveRef(for: hash)
                guard cachedMemJPEG != nil || (client.isConnected && liveCamRef != nil) else {
                    continue
                }

                activeBackgroundCopyHash = hash
                backgroundCopyProgress = 0.02
                db.updateVaultCopyState(assetHash: hash, state: .downloading)

                let dest = vault.destinationURLForVault(assetHash: hash, ext: ext)
                do {
                    if let cachedMemJPEG {
                        try await Task.detached(priority: .utility) {
                            try cachedMemJPEG.write(to: dest.url, options: .atomic)
                        }.value
                        backgroundCopyProgress = 0.85
                    } else if let ref = liveCamRef {
                        let speed = try await client.streamAssetToFile(
                            objID: ref.objID,
                            kind: kind,
                            destinationURL: dest.url,
                            onProgress: { [weak self] received, total, mbps in
                                Task { @MainActor in
                                    guard let self,
                                          self.backgroundCopyGen == gen,
                                          self.activeBackgroundCopyHash == hash else { return }
                                    if total > 0 {
                                        self.backgroundCopyProgress = min(0.99, Double(received) / Double(total))
                                    }
                                    if mbps > 0 { self.lastSpeedMBps = mbps }
                                }
                            }
                        )
                        guard self.backgroundCopyGen == gen, !Task.isCancelled else {
                            reconcileStaleBackgroundCopy(hash: hash, destURL: dest.url, gen: gen, allowRequeue: true)
                            return
                        }
                        if speed > 0 { lastSpeedMBps = speed }
                    }
                    guard self.backgroundCopyGen == gen, !Task.isCancelled else {
                        reconcileStaleBackgroundCopy(hash: hash, destURL: dest.url, gen: gen, allowRequeue: true)
                        return
                    }

                    // Compute SHA-256 & persist thumb/EXIF off-main (never pollutes Apple Photos!)
                    let useHD = saveHDThumbnails
                    let objIDForExif = liveCamRef?.objID ?? 0
                    let (digest, gridThumb): (String?, UIImage?) = await Task.detached(priority: .utility) {
                        let sha = PhotoAssetHash.sha256File(url: dest.url)
                        var thumbOut: UIImage? = nil
                        if vKind != .video {
                            if let data = try? Data(contentsOf: dest.url, options: .mappedIfSafe),
                               let exif = GalleryImageCache.extractExifFromImageData(data, objID: objIDForExif) {
                                LibraryDatabase.shared.upsertAssetMetadata(assetHash: hash, exif: exif)
                            }
                            if useHD,
                               let encoded = GalleryImageCache.encodeHDImage(
                                   fromFile: dest.url,
                                   maxPixel: GalleryImageCache.hdMaxPixelSize,
                                   heicQuality: GalleryImageCache.hdHEICQuality
                               ) {
                                LocalMediaVault.shared.storePersistentHDThumb(
                                    data: encoded.data,
                                    isHEIC: encoded.isHEIC,
                                    for: hash
                                )
                                LibraryDatabase.shared.markPersistentThumb(assetHash: hash, hasThumb: true)
                                thumbOut = GalleryImageCache.decodeImage(from: encoded.data, maxPixel: 360)
                                if let thumbOut {
                                    GalleryImageCache.shared.cacheDecodedThumbnail(thumbOut, for: hash)
                                }
                            } else if let data = try? Data(contentsOf: dest.url, options: .mappedIfSafe),
                                      let thumb = GalleryImageCache.decodeImage(from: data, maxPixel: 360),
                                      let tData = thumb.jpegData(compressionQuality: 0.78) {
                                LocalMediaVault.shared.storePersistentThumb(data: tData, for: hash)
                                LibraryDatabase.shared.markPersistentThumb(assetHash: hash, hasThumb: true)
                                thumbOut = thumb
                            }
                        }
                        return (sha, thumbOut)
                    }.value
                    guard self.backgroundCopyGen == gen, !Task.isCancelled else {
                        // Do not overwrite DB or delete destURL if a newer generation took over!
                        reconcileStaleBackgroundCopy(hash: hash, destURL: dest.url, gen: gen, allowRequeue: true)
                        return
                    }
                    if let gridThumb {
                        putThumbnail(gridThumb, for: hash)
                    }

                    db.updateVaultCopyState(
                        assetHash: hash,
                        state: .ready,
                        relPath: dest.relPath,
                        kind: vKind,
                        contentSHA256: digest
                    )
                    activeBackgroundCopyHash = nil
                    backgroundCopyProgress = 0
                    reloadLibraryFromDB()
                    refreshCacheSize()
                } catch {
                    // P1-6: Re-queue on cancellation OR transient connection/timeout failures
                    let shouldRequeue: Bool
                    switch error {
                    case GalleryClientError.cancelled,
                         BUDPError.cancelled,
                         GalleryClientError.notConnected,
                         GalleryClientError.socketIO,
                         GalleryClientError.timeout:
                        shouldRequeue = true
                    default:
                        shouldRequeue = false
                    }

                    reconcileStaleBackgroundCopy(hash: hash, destURL: dest.url, gen: gen, allowRequeue: shouldRequeue)
                    if shouldRequeue && self.backgroundCopyGen == gen && !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                    }
                }
            }
        }
    }

    // MARK: - Explicit Download to Apple Photos (Default JPG, Zero Prompt!)

    private enum PhotoLibraryPrimarySource {
        case file(URL)
        case data(Data, fileName: String)
    }

    private func addPrimaryResource(_ source: PhotoLibraryPrimarySource, isVideo: Bool, to req: PHAssetCreationRequest) {
        let opts = PHAssetResourceCreationOptions()
        opts.shouldMoveFile = false
        switch source {
        case .file(let url):
            req.addResource(with: isVideo ? .video : .photo, fileURL: url, options: opts)
        case .data(let data, let fileName):
            opts.originalFilename = fileName
            req.addResource(with: .photo, data: data, options: opts)
        }
    }

    /// Saves ONLY when explicitly triggered by user Download.
    /// Default `format = .jpg` runs immediately with no prompt.
    func downloadAndSave(assets toDownload: [LibraryAsset], format: DownloadFormatOption = .jpg, lang: AppLanguage) {
        guard downloadJobTask == nil, !toDownload.isEmpty else { return }

        // Allow saving from App Private Vault or RAM-only full JPG LRU even when offline!
        let canProceedLocally = toDownload.allSatisfy { asset in
            if asset.vaultCopyState == .ready, let rel = asset.vaultRelPath, vault.vaultOriginalExists(relPath: rel) {
                if asset.mediaType.isVideo { return true }
                switch format {
                case .jpg: return asset.vaultKind == .jpg
                case .rawOnly: return asset.vaultKind == .raw
                case .jpgAndRaw: return false
                }
            }
            return format == .jpg && hasReusableInMemoryJPEG(for: asset)
        }
        guard client.isConnected || canProceedLocally else {
            showBanner(lang.t("Connect camera to download originals", "请先连接相机以下载原图"))
            return
        }
        if !canProceedLocally && isPreparingShareFile {
            showBanner(lang.t("Wait for share preparation to finish", "请等待当前分享文件准备完成"))
            return
        }

        if !canProceedLocally {
            activePreviewTask?.cancel()
            if streamingKey != nil || isPrefetchingPreview || isFetchingThumbBatch || activeBackgroundCopyHash != nil {
                client.cancelActiveTransfer()
                streamingKey = nil
                isPrefetchingPreview = false
            }
        }

        downloadJobTask = Task {
            defer {
                self.downloadTask = nil
                self.downloadJobTask = nil
                if let curKey = self.activeViewerKey, self.previewImages[curKey] == nil,
                   let curAsset = self.assetByHash[curKey] {
                    self.openViewerAsset(curAsset, in: self.allPhotosDisplayAssets)
                }
                if !self.backgroundCopyQueue.isEmpty && self.client.isConnected {
                    self.pumpBackgroundCopyQueue()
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

            for (idx, asset) in toDownload.enumerated() {
                guard !Task.isCancelled else { break }
                let h = asset.assetHash
                let ref = liveRef(for: h)

                do {
                    // Fast path 1: if matching file already exists in App Private Vault and format is compatible, export locally!
                    let vaultMatchesFormat: Bool = {
                        guard asset.vaultCopyState == .ready, let rel = asset.vaultRelPath, vault.vaultOriginalExists(relPath: rel) else {
                            return false
                        }
                        if asset.mediaType.isVideo { return true }
                        switch format {
                        case .jpg: return asset.vaultKind == .jpg
                        case .rawOnly: return asset.vaultKind == .raw
                        case .jpgAndRaw: return false
                        }
                    }()

                    var primarySource: PhotoLibraryPrimarySource? = nil
                    var secondaryRawURL: URL? = nil
                    var saveAsVideo = asset.mediaType.isVideo

                    let defaultJPGName = asset.mediaType.hasJPEG ? asset.primaryFileName : "\(asset.stem).JPG"
                    if vaultMatchesFormat, let rel = asset.vaultRelPath {
                        primarySource = .file(vault.vaultOriginalURL(relPath: rel))
                    } else if format == .jpg && !asset.mediaType.isVideo,
                              let cachedJPEG = cache.inMemoryJPEG(for: h) {
                        // Fast path 2: RAM-only full JPG LRU hit — zero camera transfer and zero temp file write!
                        downloadTask = GalleryDownloadTaskState(
                            fileName: defaultJPGName,
                            receivedBytes: cachedJPEG.count,
                            totalBytes: cachedJPEG.count,
                            speedMBps: lastSpeedMBps,
                            batchIndex: idx + 1,
                            batchTotal: toDownload.count
                        )
                        primarySource = .data(cachedJPEG, fileName: defaultJPGName)
                    } else if let ref, client.isConnected {
                        if asset.mediaType.isVideo {
                            let fileName = asset.primaryFileName
                            let dst = batchDir.appendingPathComponent(fileName)
                            downloadTask = GalleryDownloadTaskState(
                                fileName: fileName, receivedBytes: 0, totalBytes: Int(asset.jpgSize),
                                speedMBps: lastSpeedMBps, batchIndex: idx + 1, batchTotal: toDownload.count
                            )
                            _ = try await streamFileWithProgress(objID: ref.objID, kind: .fullRAW, fileName: fileName, dst: dst, batchIdx: idx + 1, batchTotal: toDownload.count)
                            primarySource = .file(dst)
                            saveAsVideo = true
                        } else if format == .jpgAndRaw && asset.mediaType == .rawJpeg {
                            let jpgName = asset.primaryFileName
                            if let cachedJPEG = cache.inMemoryJPEG(for: h) {
                                // Skip re-downloading JPG; only stream paired RAW from camera.
                                primarySource = .data(cachedJPEG, fileName: jpgName)
                            } else {
                                let jpgDst = batchDir.appendingPathComponent(jpgName)
                                _ = try await streamFileWithProgress(objID: ref.objID, kind: .fullJPG, fileName: jpgName, dst: jpgDst, batchIdx: idx + 1, batchTotal: toDownload.count)
                                primarySource = .file(jpgDst)
                            }

                            let rawName = asset.rawFileName
                            let rawDst = batchDir.appendingPathComponent(rawName)
                            _ = try await streamFileWithProgress(objID: ref.objID, kind: .fullRAW, fileName: rawName, dst: rawDst, batchIdx: idx + 1, batchTotal: toDownload.count)
                            secondaryRawURL = rawDst
                        } else if format == .rawOnly && asset.mediaType.hasRAW {
                            let rawName = asset.rawFileName
                            let rawDst = batchDir.appendingPathComponent(rawName)
                            _ = try await streamFileWithProgress(objID: ref.objID, kind: .fullRAW, fileName: rawName, dst: rawDst, batchIdx: idx + 1, batchTotal: toDownload.count)
                            primarySource = .file(rawDst)
                        } else {
                            // Default JPG (or embedded JPEG for RAW-only)
                            let jpgDst = batchDir.appendingPathComponent(defaultJPGName)
                            _ = try await streamFileWithProgress(objID: ref.objID, kind: .fullJPG, fileName: defaultJPGName, dst: jpgDst, batchIdx: idx + 1, batchTotal: toDownload.count)
                            primarySource = .file(jpgDst)
                        }
                    } else {
                        continue
                    }

                    guard let finalPrimary = primarySource else { continue }

                    let result = try await saveFilesToPhotoLibrary(
                        primary: finalPrimary,
                        pairedRawURL: secondaryRawURL,
                        isVideo: saveAsVideo,
                        album: targetAlbum
                    )
                    if result.addedToAlbum { savedIntoAlbum = true }

                    // Pin a crisp 1620×1080 HEIC preview for fast offline review (and upgrade persistent thumb if enabled)
                    let useHD = saveHDThumbnails && keepStreamedThumbnails
                    var fallbackVaultRel: String? = nil
                    var fallbackVaultKind: VaultMediaKind? = nil
                    if !saveAsVideo {
                        let encodedResult: (data: Data, isHEIC: Bool, gridThumb: UIImage?)? = await Task.detached(priority: .utility) {
                            let encoded: (data: Data, isHEIC: Bool, decodedImage: UIImage)?
                            switch finalPrimary {
                            case .file(let url):
                                encoded = GalleryImageCache.encodeHDImage(
                                    fromFile: url,
                                    maxPixel: GalleryImageCache.hdMaxPixelSize,
                                    heicQuality: GalleryImageCache.hdHEICQuality
                                )
                            case .data(let data, _):
                                encoded = GalleryImageCache.encodeHDImage(
                                    from: data,
                                    maxPixel: GalleryImageCache.hdMaxPixelSize,
                                    heicQuality: GalleryImageCache.hdHEICQuality
                                )
                            }
                            guard let encoded else { return nil }
                            let gThumb = GalleryImageCache.decodeImage(from: encoded.data, maxPixel: 360)
                            return (encoded.data, encoded.isHEIC, gThumb)
                        }.value
                        if let encodedResult {
                            vault.storePinnedPreview(data: encodedResult.data, isHEIC: encodedResult.isHEIC, for: h)
                            if useHD {
                                vault.storePersistentHDThumb(data: encodedResult.data, isHEIC: encodedResult.isHEIC, for: h)
                                db.markPersistentThumb(assetHash: h, hasThumb: true)
                                if let gThumb = encodedResult.gridThumb {
                                    cache.cacheDecodedThumbnail(gThumb, for: h)
                                    putThumbnail(gThumb, for: h)
                                }
                            }
                        }
                        if !canUseAlbum && asset.vaultRelPath == nil {
                            let ext = format == .rawOnly && asset.mediaType.hasRAW ? "RW2" : "JPG"
                            let dst = vault.destinationURLForVault(assetHash: h, ext: ext)
                            switch finalPrimary {
                            case .file(let url):
                                if (try? FileManager.default.copyItem(at: url, to: dst.url)) != nil {
                                    fallbackVaultRel = dst.relPath
                                    fallbackVaultKind = (ext == "RW2") ? .raw : .jpg
                                }
                            case .data(let data, _):
                                if (try? data.write(to: dst.url, options: .atomic)) != nil {
                                    fallbackVaultRel = dst.relPath
                                    fallbackVaultKind = (ext == "RW2") ? .raw : .jpg
                                }
                            }
                        }
                    }

                    db.markDownloadedToPhotos(
                        assetHash: h,
                        phAssetLocalID: result.localIdentifier,
                        vaultRelPath: fallbackVaultRel,
                        vaultKind: fallbackVaultKind
                    )
                    savedCount += 1
                } catch {
                    if case GalleryClientError.cancelled = error { break }
                    if case BUDPError.cancelled = error { break }
                    showBanner("\(asset.primaryFileName): \(error.localizedDescription)")
                    break
                }
            }

            reloadLibraryFromDB()
            refreshCacheSize()

            if savedCount > 0 {
                if savedIntoAlbum {
                    showBanner(lang.t(
                        "Saved \(savedCount) item(s) to \"\(Self.photosAlbumTitle)\" album",
                        "已保存 \(savedCount) 项到「\(Self.photosAlbumTitle)」相簿"
                    ))
                } else {
                    showBanner(lang.t(
                        "Saved \(savedCount) item(s) to Photos",
                        "已保存 \(savedCount) 项到系统相册"
                    ))
                }
            }
        }
    }

    private func streamFileWithProgress(
        objID: UInt32,
        kind: GalleryProtocol.AssetKind,
        fileName: String,
        dst: URL,
        batchIdx: Int,
        batchTotal: Int
    ) async throws -> Double {
        let speed = try await client.streamAssetToFile(
            objID: objID,
            kind: kind,
            destinationURL: dst,
            onProgress: { [weak self] received, total, mbps in
                Task { @MainActor in
                    guard let self, self.downloadJobTask != nil else { return }
                    self.downloadTask = GalleryDownloadTaskState(
                        fileName: fileName,
                        receivedBytes: received,
                        totalBytes: total,
                        speedMBps: mbps,
                        batchIndex: batchIdx,
                        batchTotal: batchTotal
                    )
                    if mbps > 0 { self.lastSpeedMBps = mbps }
                }
            }
        )
        if speed > 0 { lastSpeedMBps = speed }
        return speed
    }

    func cancelDownload() {
        downloadJobTask?.cancel()
        client.cancelActiveTransfer()
    }

    // MARK: - Verified In-Camera Delete (NEVER deletes local phone copies!)

    func deleteFromCamera(
        assets toDelete: [LibraryAsset],
        mask: GalleryProtocol.DeleteMask = .all,
        lang: AppLanguage
    ) async -> [String] {
        guard client.isConnected, cameraSupportsDelete, !isDeletingFromCamera, !toDelete.isEmpty else {
            return []
        }
        // P2-7: Do not block behind an active download on ioQueue.
        if isDownloading {
            showBanner(lang.t("Wait for download to finish before deleting", "请等待当前下载完成后再删除"))
            return []
        }

        isDeletingFromCamera = true
        backgroundCopyGen &+= 1
        activePreviewTask?.cancel()
        backgroundCopyTask?.cancel()
        backgroundCopyTask = nil
        activeBackgroundCopyHash = nil
        backgroundCopyProgress = 0
        if isFetchingThumbBatch || streamingKey != nil || isPrefetchingPreview {
            client.cancelActiveTransfer()
            streamingKey = nil
            isPrefetchingPreview = false
        }
        // Small settle gap so any cancelled transfer unwinds cleanly on camera
        try? await Task.sleep(nanoseconds: 60_000_000)

        var purgedThumbHashes: [String] = []
        defer {
            isDeletingFromCamera = false
            reloadLibraryFromDB()
            if !purgedThumbHashes.isEmpty {
                let toPurge = purgedThumbHashes
                vault.deletePersistentThumbs(for: toPurge) { [weak self] in
                    self?.refreshCacheSize()
                }
            } else {
                refreshCacheSize()
            }
        }

        var deletedHashes: [String] = []
        var skippedProtected = 0
        var lastError: String? = nil

        for asset in toDelete {
            let h = asset.assetHash
            guard let ref = liveRef(for: h) else { continue }
            if ref.isProtected {
                skippedProtected += 1
                continue
            }
            do {
                let rsp = try await client.deleteCameraItem(ref.item, mask: mask)
                if rsp.remainingMediaType == 0 {
                    liveRefsByHash[h]?.removeAll { $0.objID == ref.objID }
                    let remainingRefs = liveRefsByHash[h] ?? []
                    if remainingRefs.isEmpty {
                        liveRefsByHash.removeValue(forKey: h)
                        deletedHashes.append(h)

                        let latestAsset = db.asset(for: h) ?? asset
                        if !latestAsset.isLocallyAvailable {
                            // Remove all phone-side previews/thumbnails for assets that were never downloaded.
                            previewImages.removeValue(forKey: h)
                            removeThumbnailFromMemory(for: h)
                            pendingThumbHashes.removeAll { $0 == h }
                            pendingThumbHashSet.remove(h)
                            backgroundCopyQueue.removeAll { $0 == h }
                            cache.removePreview(for: h)
                            cache.removeThumbnail(for: h)
                            vault.deletePinnedPreview(for: h)
                            purgedThumbHashes.append(h)

                            if !latestAsset.isFavorited && latestAsset.collectionCount == 0 {
                                metadataByKey.removeValue(forKey: h)
                                cache.removeMetadata(for: h)
                                _ = db.deleteUnreferencedAsset(assetHash: h)
                            } else {
                                db.markDeletedOnCamera(assetHash: h, remainingMediaType: 0, newJpgSize: 0, newRawSize: 0)
                                db.markPersistentThumb(assetHash: h, hasThumb: false)
                                if latestAsset.vaultCopyState != .none && latestAsset.vaultCopyState != .ready {
                                    db.updateVaultCopyState(assetHash: h, state: .none)
                                }
                            }
                        } else {
                            // P2-10: Keep already-downloaded phone copies untouched.
                            db.markDeletedOnCamera(assetHash: h, remainingMediaType: 0, newJpgSize: 0, newRawSize: 0)
                        }
                    }
                } else {
                    let remType = CameraMediaType(rawValue: rsp.remainingMediaType) ?? .raw
                    let newJpg = rsp.deletedMask.contains(.jpg) ? UInt32(0) : ref.jpgSize
                    let newRaw = rsp.deletedMask.contains(.raw) ? UInt32(0) : ref.rawSize
                    db.markDeletedOnCamera(
                        assetHash: h,
                        remainingMediaType: remType.rawValue,
                        newJpgSize: UInt64(newJpg),
                        newRawSize: UInt64(newRaw)
                    )
                    // Refresh liveRef entry with updated sizes/mediaType
                    if let idx = liveRefsByHash[h]?.firstIndex(where: { $0.objID == ref.objID }) {
                        let old = ref.item
                        let updatedItem = CameraPhotoItem(
                            objID: old.objID,
                            slotIndex: old.slotIndex,
                            mediaType: remType,
                            stem: old.stem,
                            dirName: old.dirName,
                            jpgSize: newJpg,
                            rawSize: newRaw,
                            captureDate: old.captureDate,
                            captureWallClock: old.captureWallClock,
                            isHSP: rsp.deletedMask.contains(.jpg) ? false : old.isHSP,
                            knownHasGPS: old.knownHasGPS,
                            isProtected: old.isProtected
                        )
                        liveRefsByHash[h]?[idx] = LiveCameraRef(
                            objID: updatedItem.objID,
                            slotIndex: updatedItem.slotIndex,
                            mediaType: remType,
                            jpgSize: newJpg,
                            rawSize: newRaw,
                            isProtected: updatedItem.isProtected,
                            item: updatedItem
                        )
                    }
                }
            } catch GalleryClientError.protectedOnCamera {
                skippedProtected += 1
            } catch {
                lastError = error.localizedDescription
            }
        }

        if !deletedHashes.isEmpty {
            showBanner(lang.t(
                "Deleted \(deletedHashes.count) photo(s) from camera",
                "已从相机删除 \(deletedHashes.count) 张照片"
            ))
        } else if skippedProtected > 0 {
            showBanner(lang.t(
                "Protected on camera — unlock on camera to delete",
                "照片已在相机中加锁保护，无法删除"
            ))
        } else if let lastError {
            showBanner(lastError)
        }
        return deletedHashes
    }

    // MARK: - Share Preparation (Offline Vault / Photos / Cache / Online Camera)

    func prepareShareFile(for asset: LibraryAsset) async -> URL? {
        let h = asset.assetHash
        let shareName = asset.mediaType.isVideo
            ? asset.primaryFileName
            : (asset.mediaType.hasJPEG ? asset.primaryFileName : "\(asset.stem).JPG")

        // 1. App Private Vault original (instant offline!)
        if let rel = asset.vaultRelPath, vault.vaultOriginalExists(relPath: rel) {
            let shareDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("LuminolShare-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
            let src = vault.vaultOriginalURL(relPath: rel)
            let dst = shareDir.appendingPathComponent(src.lastPathComponent)
            if (try? FileManager.default.copyItem(at: src, to: dst)) != nil {
                return dst
            }
            try? FileManager.default.removeItem(at: shareDir)
        }

        // 2. Apple Photos asset (instant offline!)
        if let phID = asset.phAssetLocalID,
           let url = await vault.exportPhotosAssetToTemp(localIdentifier: phID, preferredFileName: shareName) {
            return url
        }

        // 2.5. RAM-only full JPG LRU hit (prefer full-resolution JPG over 1620×1080 HEIC fallback!)
        if !asset.mediaType.isVideo, let cachedJPEG = cache.inMemoryJPEG(for: h) {
            let shareDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("LuminolShare-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
            let dst = shareDir.appendingPathComponent(shareName)
            if (try? cachedJPEG.write(to: dst, options: .atomic)) != nil {
                return dst
            }
            try? FileManager.default.removeItem(at: shareDir)
        }

        // 3. Persistent HD thumb, pinned preview, or ephemeral preview cache
        if !asset.mediaType.isVideo {
            if let srcURL = vault.persistentHDThumbURL(for: h)
                ?? vault.pinnedPreviewExistingURL(for: h)
                ?? cache.previewDataURL(for: h) {
                let shareDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("LuminolShare-\(UUID().uuidString)", isDirectory: true)
                try? FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
                let outName = srcURL.pathExtension.lowercased() == "heic" ? "\(asset.stem).HEIC" : shareName
                let dst = shareDir.appendingPathComponent(outName)
                if (try? FileManager.default.copyItem(at: srcURL, to: dst)) != nil {
                    return dst
                }
                try? FileManager.default.removeItem(at: shareDir)
            }
        }

        // 4. Online camera stream (P2-15: coordinate with active transfers & liveSyncTask)
        guard client.isConnected, !isDownloading, !isDeletingFromCamera, let ref = liveRef(for: h) else { return nil }
        isPreparingShareFile = true
        if isFetchingThumbBatch || streamingKey != nil || isPrefetchingPreview || activeBackgroundCopyHash != nil {
            client.cancelActiveTransfer()
            streamingKey = nil
            isPrefetchingPreview = false
        }
        defer { isPreparingShareFile = false }
        let shareDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LuminolShare-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
        let dst = shareDir.appendingPathComponent(shareName)
        do {
            let kind: GalleryProtocol.AssetKind = asset.mediaType.isVideo
                ? .fullRAW
                : (asset.mediaType.hasJPEG ? .fullJPG : .preview)
            _ = try await client.streamAssetToFile(
                objID: ref.objID,
                kind: kind,
                destinationURL: dst,
                onProgress: { _, _, _ in }
            )
            return dst
        } catch {
            try? FileManager.default.removeItem(at: shareDir)
            return nil
        }
    }

    // MARK: - Storage & Cache Management

    func refreshCacheSize() {
        Task.detached(priority: .utility) {
            let ephemeral = GalleryImageCache.shared.diskUsageBytes()
            let orphans = LibraryDatabase.shared.countOrphanedDeletedThumbs()
            let breakdown = LocalMediaVault.shared.storageBreakdown(
                ephemeralCacheBytes: ephemeral,
                orphanedDeletedThumbCount: orphans
            )
            await MainActor.run { self.storageBreakdown = breakdown }
        }
    }

    /// Clears ONLY temporary preview caches (never touches persistent thumbs, Favorites, or Vault!).
    func clearCache() {
        previewImages.removeAll()
        cache.clearEphemeralCache { [weak self] in
            self?.refreshCacheSize()
        }
    }

    /// Clears camera-only persistent thumbnails (preserves Downloaded, Favorites & Collections!).
    func clearCameraOnlyPersistentThumbnails() {
        let hashes = db.clearAllCameraOnlyThumbFlags()
        for h in hashes {
            removeThumbnailFromMemory(for: h)
        }
        reloadLibraryFromDB()
        vault.deletePersistentThumbs(for: hashes) { [weak self] in
            self?.refreshCacheSize()
        }
    }

    /// Removes orphaned thumbnails & DB rows for photos deleted from camera with no local copy or collection.
    func cleanOrphanedDeletedThumbnails() {
        let hashes = db.pruneOrphanedDeletedAssets()
        for h in hashes {
            removeThumbnailFromMemory(for: h)
            cache.removePreview(for: h)
        }
        reloadLibraryFromDB()
        vault.deletePersistentThumbs(for: hashes) { [weak self] in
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

    // MARK: - Apple Photos Helpers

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

    private func saveFilesToPhotoLibrary(
        primary: PhotoLibraryPrimarySource,
        pairedRawURL: URL?,
        isVideo: Bool,
        album: PHAssetCollection?
    ) async throws -> (localIdentifier: String?, addedToAlbum: Bool) {
        // Attempt paired RAW+JPEG creation first when both URLs are supplied
        if let rawURL = pairedRawURL, !isVideo {
            var createdID: String?
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let req = PHAssetCreationRequest.forAsset()
                    self.addPrimaryResource(primary, isVideo: false, to: req)
                    let optsR = PHAssetResourceCreationOptions()
                    optsR.shouldMoveFile = false
                    req.addResource(with: .alternatePhoto, fileURL: rawURL, options: optsR)
                    createdID = req.placeholderForCreatedAsset?.localIdentifier
                    if let album, let placeholder = req.placeholderForCreatedAsset,
                       let albumReq = PHAssetCollectionChangeRequest(for: album) {
                        albumReq.addAssets([placeholder] as NSFastEnumeration)
                    }
                }
                return (createdID, album != nil)
            } catch {
                // Fallback: save JPG and RAW as two separate assets so nothing is lost
                var jpgID: String?
                try await PHPhotoLibrary.shared().performChanges {
                    let reqJ = PHAssetCreationRequest.forAsset()
                    self.addPrimaryResource(primary, isVideo: false, to: reqJ)
                    jpgID = reqJ.placeholderForCreatedAsset?.localIdentifier

                    let reqR = PHAssetCreationRequest.forAsset()
                    let optsR = PHAssetResourceCreationOptions()
                    optsR.shouldMoveFile = false
                    reqR.addResource(with: .photo, fileURL: rawURL, options: optsR)

                    if let album, let albumReq = PHAssetCollectionChangeRequest(for: album) {
                        var placeholders: [PHObjectPlaceholder] = []
                        if let p1 = reqJ.placeholderForCreatedAsset { placeholders.append(p1) }
                        if let p2 = reqR.placeholderForCreatedAsset { placeholders.append(p2) }
                        if !placeholders.isEmpty {
                            albumReq.addAssets(placeholders as NSFastEnumeration)
                        }
                    }
                }
                return (jpgID, album != nil)
            }
        }

        if let album {
            var createdID: String?
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let req = PHAssetCreationRequest.forAsset()
                    self.addPrimaryResource(primary, isVideo: isVideo, to: req)
                    createdID = req.placeholderForCreatedAsset?.localIdentifier
                    if let placeholder = req.placeholderForCreatedAsset,
                       let albumReq = PHAssetCollectionChangeRequest(for: album) {
                        albumReq.addAssets([placeholder] as NSFastEnumeration)
                    }
                }
                return (createdID, true)
            } catch {
                // Fallback if album was deleted or restricted under Limited Photos access
            }
        }

        var createdID: String?
        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCreationRequest.forAsset()
            self.addPrimaryResource(primary, isVideo: isVideo, to: req)
            createdID = req.placeholderForCreatedAsset?.localIdentifier
        }
        return (createdID, false)
    }
}
