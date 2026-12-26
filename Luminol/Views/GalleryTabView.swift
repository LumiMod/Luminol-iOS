import SwiftUI

/// Offline-first Gallery tab:
///   - Compact Camera Online/Offline status pill (never locks you out of local photos!)
///   - 3-mode switcher: All Photos / Downloaded / Collections
///   - Deterministic date-grouped 3-column grid with context menus & multi-select
///   - Default 1-tap JPG download (zero prompt!) + optional JPG+RAW / RAW-only menu
///   - Two-step confirmed safe deletion on camera
struct GalleryTabView: View {
    @EnvironmentObject private var bleManager: BLEGeotagManager
    @StateObject private var store = GalleryStore.shared

    @State private var viewerContext: ViewerContext? = nil
    @State private var isSelecting = false
    @State private var selectedHashes: Set<String> = []
    @State private var showConnectSheet = false
    @State private var collectionSheetAssets: [LibraryAsset]? = nil
    @State private var pendingDeleteAssets: [LibraryAsset] = []
    @State private var scrubFrameStore = GridScrubFrameStore()

    private struct ViewerContext: Identifiable {
        let id = UUID()
        let items: [LibraryAsset]
        let initialHash: String
    }

    private var lang: AppLanguage { bleManager.appLanguage }

    private let gridColumns = [
        GridItem(.flexible(), spacing: 2),
        GridItem(.flexible(), spacing: 2),
        GridItem(.flexible(), spacing: 2)
    ]

    private static let dayHeaderFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private var activeGridAssets: [LibraryAsset] {
        switch store.viewMode {
        case .allPhotos: return store.allPhotosDisplayAssets
        case .downloaded: return store.downloadedAssets
        case .collections: return []
        }
    }

    private var selectedAssets: [LibraryAsset] {
        activeGridAssets.filter { selectedHashes.contains($0.assetHash) }
    }

    private var shouldShowFullScreenConnect: Bool {
        !store.connectionState.isConnected && store.allAssets.isEmpty
    }

    var body: some View {
        NavigationStack {
            Group {
                if shouldShowFullScreenConnect {
                    ConnectCameraListView(store: store, bleManager: bleManager, lang: lang)
                } else {
                    libraryMainBody
                }
            }
            .navigationTitle(lang.t("Gallery", "相机相册"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { galleryToolbar }
            .overlay(alignment: .bottom) {
                VStack(spacing: 8) {
                    if let msg = store.bannerMessage {
                        Text(msg)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial)
                            .clipShape(Capsule())
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    if let dl = store.downloadTask {
                        batchDownloadBar(dl)
                    } else if isSelecting && store.viewMode != .collections {
                        if selectedHashes.isEmpty {
                            Text(lang.t(
                                "Tap or hold & drag to select photos",
                                "轻点选择，或按住片刻滑动批量选择"
                            ))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial)
                            .clipShape(Capsule())
                        } else {
                            selectionActionBar
                        }
                    }
                }
                .padding(.bottom, 10)
            }
            .fullScreenCover(item: $viewerContext) { ctx in
                PhotoViewerView(
                    store: store,
                    items: ctx.items,
                    initialHash: ctx.initialHash,
                    lang: lang,
                    allowLiveJump: store.viewMode == .allPhotos
                )
            }
            .sheet(isPresented: $showConnectSheet) {
                NavigationStack {
                    ConnectCameraListView(store: store, bleManager: bleManager, lang: lang)
                        .navigationTitle(lang.t("Connect Camera", "连接相机"))
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(lang.t("Done", "完成")) { showConnectSheet = false }
                            }
                        }
                }
                .onChange(of: store.connectionState) { state in
                    if state.isConnected { showConnectSheet = false }
                }
            }
            .sheet(
                isPresented: Binding(
                    get: { collectionSheetAssets != nil },
                    set: { if !$0 { collectionSheetAssets = nil } }
                )
            ) {
                if let targetAssets = collectionSheetAssets {
                    AddToCollectionSheet(store: store, assets: targetAssets, lang: lang)
                }
            }
            .cameraDeleteConfirmation(assets: $pendingDeleteAssets, lang: lang) { toDelete in
                Task {
                    _ = await store.deleteFromCamera(assets: toDelete, mask: .all, lang: lang)
                    isSelecting = false
                    selectedHashes.removeAll()
                }
            }
            .onChange(of: store.viewMode) { _ in
                isSelecting = false
                selectedHashes.removeAll()
                scrubFrameStore.frames.removeAll(keepingCapacity: false)
            }
            .onChange(of: store.slotFilter) { _ in
                let visible = Set(activeGridAssets.map(\.assetHash))
                selectedHashes.formIntersection(visible)
            }
            .onChange(of: store.downloadedFilter) { _ in
                let visible = Set(activeGridAssets.map(\.assetHash))
                selectedHashes.formIntersection(visible)
            }
            .onChange(of: isSelecting) { selecting in
                if !selecting {
                    scrubFrameStore.frames.removeAll(keepingCapacity: false)
                }
            }
            .onAppear {
                store.startAutoDiscoveryLoop()
            }
            .onDisappear {
                store.stopAutoDiscoveryLoop()
            }
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var galleryToolbar: some ToolbarContent {
        if !shouldShowFullScreenConnect && store.viewMode != .collections && !activeGridAssets.isEmpty {
            ToolbarItem(placement: .topBarLeading) {
                HStack(spacing: 12) {
                    Button(isSelecting ? lang.t("Cancel", "取消") : lang.t("Select", "选择")) {
                        isSelecting.toggle()
                        if !isSelecting { selectedHashes.removeAll() }
                    }
                    if isSelecting {
                        let allHashes = Set(activeGridAssets.map(\.assetHash))
                        let allPicked = !allHashes.isEmpty && allHashes.isSubset(of: selectedHashes)
                        Button(allPicked ? lang.t("None", "全不选") : lang.t("All", "全选")) {
                            if allPicked {
                                selectedHashes.removeAll()
                            } else {
                                selectedHashes = allHashes
                            }
                        }
                        .font(.subheadline)
                    }
                }
            }
        }

        if store.connectionState.isConnected {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        Task { await store.reloadCatalog(forceRescan: true, isUserRefresh: true, lang: lang) }
                    } label: {
                        Label(lang.t("Refresh Photos", "刷新照片列表"), systemImage: "arrow.clockwise")
                    }
                    Button {
                        store.toggleHighSpeedMode()
                    } label: {
                        Label(lang.t("High-Speed Transfer", "切换高速传输"), systemImage: "bolt.circle")
                    }
                    if store.cameraSupportsLiveSync {
                        Button {
                            store.liveAutoSync.toggle()
                        } label: {
                            Label(
                                store.liveAutoSync
                                    ? lang.t("Pause Live Auto-Update", "暂停边拍边更新")
                                    : lang.t("Enable Live Auto-Update", "开启边拍边更新"),
                                systemImage: store.liveAutoSync ? "dot.radiowaves.left.and.right" : "pause.circle"
                            )
                        }
                    }
                    Divider()
                    Button(role: .destructive) {
                        isSelecting = false
                        selectedHashes.removeAll()
                        store.disconnect()
                    } label: {
                        Label(lang.t("Disconnect", "断开连接"), systemImage: "wifi.slash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    if shouldShowFullScreenConnect {
                        store.discoverCameras()
                    } else {
                        showConnectSheet = true
                    }
                } label: {
                    Label(lang.t("Connect", "连接"), systemImage: "wifi")
                }
            }
        }
    }

    // MARK: - Offline-First Library Body

    private var libraryMainBody: some View {
        VStack(spacing: 0) {
            statusAndModeHeader

            switch store.viewMode {
            case .allPhotos:
                photoGridSection(
                    assets: store.allPhotosDisplayAssets,
                    emptyIcon: "photo.on.rectangle.angled",
                    emptyText: store.connectionState.isConnected
                        ? lang.t("No matching photos", "暂无符合条件的照片")
                        : lang.t("No cached photos yet. Connect your camera to browse.", "暂无缓存照片，连接相机即可浏览。")
                )
            case .downloaded:
                photoGridSection(
                    assets: store.downloadedAssets,
                    emptyIcon: "arrow.down.circle",
                    emptyText: lang.t(
                        "No downloaded or copied photos yet.\nTap Download or Favorite a photo to keep it offline.",
                        "暂无已下载或本地拷贝的照片。\n点击「下载」或「收藏」即可离线回看。"
                    )
                )
            case .collections:
                CollectionsView(store: store, lang: lang)
            }
        }
    }

    private var statusAndModeHeader: some View {
        VStack(spacing: 8) {
            // Compact Online / Offline Status Strip
            if case .connected(let host, let model, _, let highSpeed) = store.connectionState {
                HStack(spacing: 8) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 8, height: 8)
                    Text(bleManager.debugMode ? "\(model) · \(host)" : model)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    if store.activeBackgroundCopyHash != nil {
                        HStack(spacing: 4) {
                            ProgressView().scaleEffect(0.55)
                            Text(lang.t("Copying", "拷贝中"))
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if store.liveAutoSync && store.cameraSupportsLiveSync {
                        Label(lang.t("Live", "实时"), systemImage: "dot.radiowaves.left.and.right")
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.blue.opacity(0.18))
                            .foregroundStyle(.blue)
                            .clipShape(Capsule())
                    }
                    if highSpeed {
                        Label(lang.t("Fast", "高速"), systemImage: "bolt.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.18))
                            .foregroundStyle(.green)
                            .clipShape(Capsule())
                    }
                    if bleManager.debugMode && store.lastSpeedMBps > 0.1 {
                        Text(String(format: "%.1f MB/s", store.lastSpeedMBps))
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
            } else {
                Button {
                    showConnectSheet = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: store.discoveredCameras.isEmpty ? "wifi.slash" : "camera.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(store.discoveredCameras.isEmpty ? Color.secondary : Color.green)
                        if let found = store.discoveredCameras.first {
                            Text(lang.t(
                                "\(found.name) nearby · Tap to connect",
                                "发现 \(found.name) · 点击连接"
                            ))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                        } else {
                            Text(lang.t(
                                "Camera offline · Viewing local library · Tap to connect",
                                "相机未连接 · 正在浏览本地相册 · 点击连接"
                            ))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                }
                .buttonStyle(.plain)
            }

            // Primary 3-Mode Switcher: All / Downloaded / Collections
            Picker("Mode", selection: $store.viewMode) {
                ForEach(GalleryViewMode.allCases) { mode in
                    Text(mode.title(in: lang)).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 12)

            // Secondary filter row
            if store.viewMode == .allPhotos && store.connectionState.isConnected && store.hasBothSlots {
                Picker("Slot", selection: $store.slotFilter) {
                    ForEach(GallerySlotFilter.allCases) { s in
                        Text(s.title(in: lang)).tag(s)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 12)
            } else if store.viewMode == .downloaded {
                Picker("Filter", selection: $store.downloadedFilter) {
                    ForEach(DownloadedFilterMode.allCases) { f in
                        Text(f.title(in: lang)).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 12)
            }

            Divider()
        }
        .background(Color(UIColor.systemBackground))
    }

    @ViewBuilder
    private func photoGridSection(assets: [LibraryAsset], emptyIcon: String, emptyText: String) -> some View {
        if store.isLoadingList && assets.isEmpty && store.viewMode == .allPhotos {
            Spacer()
            ProgressView(lang.t("Loading camera catalog...", "正在加载相机相册目录..."))
            Spacer()
        } else if assets.isEmpty {
            Spacer()
            VStack(spacing: 10) {
                Image(systemName: emptyIcon)
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text(emptyText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }
            Spacer()
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(groupByDate(assets), id: \.dateTitle) { group in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(group.dateTitle)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("\(group.items.count)")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.top, 4)

                            LazyVGrid(columns: gridColumns, spacing: 2) {
                                ForEach(group.items) { asset in
                                    LibraryGridCell(
                                        asset: asset,
                                        thumbnail: store.thumbnails[asset.assetHash],
                                        isLiveOnCamera: store.isAssetLiveOnCamera(asset.assetHash),
                                        isCopyingToVault: store.activeBackgroundCopyHash == asset.assetHash,
                                        isSelecting: isSelecting,
                                        isSelected: selectedHashes.contains(asset.assetHash)
                                    )
                                    .onAppear {
                                        store.requestThumbnailIfNeeded(for: asset)
                                    }
                                    .trackScrubCellFrame(id: asset.assetHash, enabled: isSelecting)
                                    .onTapGesture {
                                        if isSelecting {
                                            if selectedHashes.contains(asset.assetHash) {
                                                selectedHashes.remove(asset.assetHash)
                                            } else {
                                                selectedHashes.insert(asset.assetHash)
                                            }
                                        } else {
                                            viewerContext = ViewerContext(items: assets, initialHash: asset.assetHash)
                                        }
                                    }
                                    .conditionalContextMenu(enabled: !isSelecting) {
                                        gridContextMenu(for: asset)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.bottom, 84)
                .onPreferenceChange(GridScrubFramesKey.self) { scrubFrameStore.frames = $0 }
                .background(
                    ScrollViewScrubBridge(
                        isEnabled: isSelecting,
                        orderedHashes: assets.map(\.assetHash),
                        frameStore: scrubFrameStore,
                        selectedHashes: $selectedHashes
                    )
                )
            }
            .refreshable {
                if store.connectionState.isConnected {
                    await store.reloadCatalog(forceRescan: true, isUserRefresh: true, lang: lang)
                }
            }
        }
    }

    @ViewBuilder
    private func gridContextMenu(for asset: LibraryAsset) -> some View {
        Button {
            _ = store.toggleFavorite(for: asset)
        } label: {
            Label(
                asset.isFavorited ? lang.t("Unfavorite", "取消收藏") : lang.t("Favorite", "收藏"),
                systemImage: asset.isFavorited ? "heart.slash" : "heart"
            )
        }

        Button {
            // P2-12: Pass explicit asset array instead of mutating selectedHashes.
            collectionSheetAssets = [asset]
        } label: {
            Label(lang.t("Add to Collection...", "添加到收藏集..."), systemImage: "folder.badge.plus")
        }

        Divider()

        // Default 1-tap JPG Download (no confirmation prompt!)
        Button {
            store.downloadAndSave(assets: [asset], format: .jpg, lang: lang)
        } label: {
            Label(
                asset.mediaType.isVideo ? lang.t("Download Video", "下载视频") : lang.t("Download JPG", "下载 JPG"),
                systemImage: "arrow.down.circle"
            )
        }

        if asset.mediaType == .rawJpeg {
            Button {
                store.downloadAndSave(assets: [asset], format: .jpgAndRaw, lang: lang)
            } label: {
                Label(lang.t("Download JPG + RAW", "下载 JPG + RAW"), systemImage: "square.stack.3d.down.right")
            }
        }
        if asset.mediaType.hasRAW {
            Button {
                store.downloadAndSave(assets: [asset], format: .rawOnly, lang: lang)
            } label: {
                Label(lang.t("Download RAW (.RW2)", "仅下载 RAW (.RW2)"), systemImage: "doc.badge.arrow.up")
            }
        }

        if store.connectionState.isConnected && store.cameraSupportsDelete && store.isAssetLiveOnCamera(asset.assetHash) {
            Divider()
            Button(role: .destructive) {
                pendingDeleteAssets = [asset]
            } label: {
                Label(lang.t("Delete from Camera", "删除相机原片"), systemImage: "trash")
            }
        }
    }

    private func groupByDate(_ assets: [LibraryAsset]) -> [(dateTitle: String, items: [LibraryAsset])] {
        var order: [String] = []
        var dict: [String: [LibraryAsset]] = [:]
        for a in assets {
            let key = Self.dayHeaderFmt.string(from: a.captureDate)
            if dict[key] == nil {
                order.append(key)
                dict[key] = []
            }
            dict[key]?.append(a)
        }
        return order.map { ($0, dict[$0] ?? []) }
    }

    // MARK: - Selection & Batch Download Bars

    private var selectionActionBar: some View {
        VStack(spacing: 8) {
            HStack {
                Text(lang.t("\(selectedAssets.count) selected", "已选 \(selectedAssets.count) 张"))
                    .font(.caption.weight(.semibold))
                Spacer()
                if selectedAssets.contains(where: { $0.mediaType.hasRAW }) {
                    Menu {
                        Button(lang.t("Download JPG + RAW", "下载 JPG + RAW")) {
                            store.downloadAndSave(assets: selectedAssets, format: .jpgAndRaw, lang: lang)
                            isSelecting = false
                            selectedHashes.removeAll()
                        }
                        Button(lang.t("Download RAW Only", "仅下载 RAW (.RW2)")) {
                            store.downloadAndSave(assets: selectedAssets, format: .rawOnly, lang: lang)
                            isSelecting = false
                            selectedHashes.removeAll()
                        }
                    } label: {
                        Label(lang.t("RAW Options", "RAW 格式"), systemImage: "ellipsis.circle")
                            .font(.caption.weight(.medium))
                    }
                }
            }

            HStack(spacing: 8) {
                // 1. Batch Download (default 1-tap JPG, zero prompt!)
                Button {
                    store.downloadAndSave(assets: selectedAssets, format: .jpg, lang: lang)
                    isSelecting = false
                    selectedHashes.removeAll()
                } label: {
                    Label(lang.t("Download", "下载"), systemImage: "arrow.down.circle.fill")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                // 2. Batch Add to Favorites / Collection
                Menu {
                    Button {
                        store.addAssets(selectedAssets, toCollection: PhotoCollection.favoritesID, lang: lang)
                        isSelecting = false
                        selectedHashes.removeAll()
                    } label: {
                        Label(lang.t("Add to Favorites", "加入个人收藏"), systemImage: "heart.fill")
                    }
                    Button {
                        collectionSheetAssets = selectedAssets
                    } label: {
                        Label(lang.t("Add to Collection...", "放入收藏集..."), systemImage: "folder.badge.plus")
                    }
                } label: {
                    Label(lang.t("Collect", "收藏夹"), systemImage: "heart.circle.fill")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                // 3. Batch Delete from Camera (2-step confirmed!)
                if store.connectionState.isConnected && store.cameraSupportsDelete &&
                    selectedAssets.contains(where: { store.isAssetLiveOnCamera($0.assetHash) }) {
                    Button(role: .destructive) {
                        pendingDeleteAssets = selectedAssets.filter { store.isAssetLiveOnCamera($0.assetHash) }
                    } label: {
                        Label(lang.t("Delete", "删除"), systemImage: "trash.fill")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 12)
    }

    private func batchDownloadBar(_ dl: GalleryDownloadTaskState) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(lang.t(
                    "Saving \(dl.fileName) (\(dl.batchIndex)/\(dl.batchTotal))",
                    "正在保存 \(dl.fileName) (\(dl.batchIndex)/\(dl.batchTotal))"
                ))
                .font(.caption.weight(.semibold))
                Spacer()
                Text("\(Int(dl.fraction * 100))%")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                Button {
                    store.cancelDownload()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
            }
            ProgressView(value: dl.fraction)
                .tint(.green)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 12)
    }
}

/// Reusable Camera Discovery / Hotspot / Manual IP connection list.
private struct ConnectCameraListView: View {
    @ObservedObject var store: GalleryStore
    @ObservedObject var bleManager: BLEGeotagManager
    let lang: AppLanguage

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: "photo.stack.fill")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(lang.t("Wireless Camera Album", "相机无线相册"))
                            .font(.headline)
                        Text(lang.t(
                            "Turn on Wireless Album in your camera's Luminol menu, then join the same Wi-Fi or camera hotspot.",
                            "在相机的 Luminol 菜单中开启「无线相册」，让手机与相机连接同一 Wi-Fi 或相机热点即可浏览和下载照片。"
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }

            Section(lang.t("Nearby Cameras", "附近的相机")) {
                if store.connectionState == .discovering {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(lang.t("Searching for cameras...", "正在搜索附近的相机..."))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } else if store.discoveredCameras.isEmpty {
                    HStack {
                        Text(lang.t("No cameras found yet", "暂未发现相机"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(lang.t("Retry", "重新搜索")) {
                            store.discoverCameras()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                } else {
                    ForEach(store.discoveredCameras) { cam in
                        Button {
                            store.connect(to: cam.host, port: cam.tcpPort)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "camera.fill")
                                    .font(.title3)
                                    .foregroundStyle(.green)
                                    .frame(width: 32)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(cam.name)
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    let totalPhotos = cam.sd1Count + cam.sd2Count
                                    if cam.sd2Count > 0 {
                                        Text(lang.t(
                                            "Card 1: \(cam.sd1Count) · Card 2: \(cam.sd2Count)",
                                            "卡槽 1：\(cam.sd1Count) 张 · 卡槽 2：\(cam.sd2Count) 张"
                                        ))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    } else {
                                        Text(lang.t(
                                            "\(totalPhotos) photos on camera",
                                            "相机内共 \(totalPhotos) 张照片"
                                        ))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    }
                                    if bleManager.debugMode {
                                        Text("\(cam.host):\(cam.tcpPort)")
                                            .font(.system(.caption2, design: .monospaced))
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }

            Section(lang.t("Other Ways to Connect", "其他连接方式")) {
                Button {
                    store.connect(to: GalleryProtocol.defaultAPHost)
                } label: {
                    Label(
                        lang.t("Connect Camera Hotspot", "连接相机直连热点"),
                        systemImage: "personalhotspot"
                    )
                }

                HStack {
                    TextField(lang.t("Camera IP Address", "输入相机地址"), text: $store.manualHost)
                        .keyboardType(.numbersAndPunctuation)
                        .font(.system(.body, design: .monospaced))
                        .autocorrectionDisabled()
                    Button(lang.t("Connect", "连接")) {
                        store.connect(to: store.manualHost)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                Toggle(isOn: $store.preferHighSpeed) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(lang.t("High-Speed Transfer", "高速无线传输"))
                        Text(lang.t(
                            "Faster photo previews and downloads",
                            "提升照片预览加载与原图下载速度"
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }

            if case .connecting = store.connectionState {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(lang.t("Connecting to camera...", "正在连接相机..."))
                            .font(.subheadline)
                    }
                }
            } else if case .failed(let msg) = store.connectionState {
                Section {
                    Label(msg, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
        .listStyle(.insetGrouped)
    }
}
