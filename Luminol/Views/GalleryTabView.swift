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
            .navigationTitle(
                isSelecting
                    ? (selectedAssets.isEmpty
                        ? lang.t("Select Photos", "选择照片")
                        : lang.t("\(selectedAssets.count) Selected", "已选 \(selectedAssets.count) 张"))
                    : lang.t("Gallery", "相机相册")
            )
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
                guard !store.isDeletingFromCamera else { return }
                Task {
                    let deleted = await store.deleteFromCamera(assets: toDelete, mask: .all, lang: lang)
                    if !deleted.isEmpty {
                        isSelecting = false
                        selectedHashes.removeAll()
                    }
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
            .onChange(of: activeGridAssets.map(\.assetHash)) { visibleIDs in
                if !selectedHashes.isEmpty {
                    selectedHashes.formIntersection(Set(visibleIDs))
                }
                if visibleIDs.isEmpty && isSelecting {
                    isSelecting = false
                    selectedHashes.removeAll()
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

    private var isGalleryConnecting: Bool {
        if bleManager.wifiJoinPhase.isBusy { return true }
        if case .connecting = store.connectionState { return true }
        return false
    }

    @ToolbarContentBuilder
    private var galleryToolbar: some ToolbarContent {
        if !shouldShowFullScreenConnect && store.viewMode != .collections && (isSelecting || !activeGridAssets.isEmpty) {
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
                    }
                }
            }
        }

        if isSelecting && store.viewMode != .collections {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        store.downloadAndSave(assets: selectedAssets, format: .jpg, lang: lang)
                        isSelecting = false
                        selectedHashes.removeAll()
                    } label: {
                        Label(lang.t("Download JPG", "下载 JPG"), systemImage: "arrow.down.circle")
                    }
                    if selectedAssets.contains(where: { $0.mediaType == .rawJpeg }) {
                        Button {
                            store.downloadAndSave(assets: selectedAssets, format: .jpgAndRaw, lang: lang)
                            isSelecting = false
                            selectedHashes.removeAll()
                        } label: {
                            Label(lang.t("Download JPG + RAW", "下载 JPG + RAW"), systemImage: "square.stack.3d.down.right")
                        }
                    }
                    if selectedAssets.contains(where: { $0.mediaType.hasRAW }) {
                        Button {
                            store.downloadAndSave(assets: selectedAssets, format: .rawOnly, lang: lang)
                            isSelecting = false
                            selectedHashes.removeAll()
                        } label: {
                            Label(lang.t("Download RAW (.RW2)", "仅下载 RAW (.RW2)"), systemImage: "doc.badge.arrow.up")
                        }
                    }
                    Divider()
                    Button {
                        store.addAssets(selectedAssets, toCollection: PhotoCollection.favoritesID, lang: lang)
                        isSelecting = false
                        selectedHashes.removeAll()
                    } label: {
                        Label(lang.t("Add to Favorites", "加入个人收藏"), systemImage: "heart")
                    }
                    Button {
                        collectionSheetAssets = selectedAssets
                    } label: {
                        Label(lang.t("Add to Collection...", "放入收藏集..."), systemImage: "folder.badge.plus")
                    }
                    if store.connectionState.isConnected && store.cameraSupportsDelete &&
                        selectedAssets.contains(where: { store.isAssetLiveOnCamera($0.assetHash) }) {
                        Divider()
                        Button(role: .destructive) {
                            pendingDeleteAssets = selectedAssets.filter { store.isAssetLiveOnCamera($0.assetHash) }
                        } label: {
                            Label(lang.t("Delete from Camera", "删除相机原片"), systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .disabled(selectedAssets.isEmpty)
            }
        } else if !shouldShowFullScreenConnect {
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 12) {
                    Button {
                        showConnectSheet = true
                    } label: {
                        if isGalleryConnecting {
                            ProgressView()
                                .scaleEffect(0.75)
                        } else if store.connectionState.isConnected {
                            Image(systemName: "wifi")
                                .foregroundStyle(.green)
                        } else {
                            Image(systemName: "wifi.slash")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityLabel(
                        isGalleryConnecting
                            ? lang.t("Connecting", "正在连接")
                            : (store.connectionState.isConnected
                                ? lang.t("Connected", "已连接")
                                : lang.t("Disconnected", "未连接"))
                    )

                    if store.connectionState.isConnected {
                        Menu {
                            Button {
                                Task { await store.reloadCatalog(forceRescan: true, isUserRefresh: true, lang: lang) }
                            } label: {
                                Label(lang.t("Refresh Photos", "刷新照片列表"), systemImage: "arrow.clockwise")
                            }
                            if store.cameraSupportsStandby {
                                Button {
                                    store.toggleCameraStandby(lang: lang)
                                } label: {
                                    Label(
                                        store.cameraInStandby
                                            ? lang.t("Wake Camera Screen & Sensor", "唤醒相机屏幕与传感器")
                                            : lang.t("Sleep Camera Screen & Sensor", "休眠相机屏幕与传感器"),
                                        systemImage: store.cameraInStandby ? "sun.max" : "moon.zzz"
                                    )
                                }
                                .disabled(store.isTogglingStandby)
                            }
                            Divider()
                            if bleManager.phase.isConnected {
                                let isSTA = (bleManager.cameraWifiStatus?.state == .staReady)
                                Button(role: .destructive) {
                                    isSelecting = false
                                    selectedHashes.removeAll()
                                    bleManager.stopCameraWifiOverBLE()
                                } label: {
                                    Label(
                                        isSTA
                                            ? lang.t("Disconnect & Stop Camera Album", "断开并停止相机无线相册")
                                            : lang.t("Disconnect & Turn Off Camera Wi-Fi", "断开并关闭相机 Wi-Fi（省电）"),
                                        systemImage: "power"
                                    )
                                }
                            }
                            Button(role: .destructive) {
                                isSelecting = false
                                selectedHashes.removeAll()
                                store.disconnect()
                            } label: {
                                Label(lang.t("Disconnect Only", "仅断开连接"), systemImage: "wifi.slash")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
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
                    groups: store.allPhotosDateGroups,
                    emptyIcon: "photo.on.rectangle.angled",
                    emptyText: store.connectionState.isConnected
                        ? lang.t("No matching photos", "暂无符合条件的照片")
                        : lang.t("No cached photos yet. Connect your camera to browse.", "暂无缓存照片，连接相机即可浏览。")
                )
            case .downloaded:
                photoGridSection(
                    assets: store.downloadedAssets,
                    groups: store.downloadedDateGroups,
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
            // Primary 3-Mode Switcher: All / Downloaded / Collections
            Picker("Mode", selection: $store.viewMode) {
                ForEach(GalleryViewMode.allCases) { mode in
                    Text(mode.title(in: lang)).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 12)
            .padding(.top, 6)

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
    private func photoGridSection(
        assets: [LibraryAsset],
        groups: [PhotoDateGroup],
        emptyIcon: String,
        emptyText: String
    ) -> some View {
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
            GeometryReader { outerGeo in
                let cellSize = max(1, floor((outerGeo.size.width - 4) / 3))
                let exactColumns = Array(repeating: GridItem(.fixed(cellSize), spacing: 2), count: 3)

                ScrollView {
                    LazyVGrid(columns: exactColumns, alignment: .leading, spacing: 2) {
                        ForEach(groups) { group in
                            Section {
                                ForEach(group.items) { asset in
                                    LibraryGridCell(
                                        asset: asset,
                                        thumbnail: store.thumbnails[asset.assetHash],
                                        isLiveOnCamera: store.isAssetLiveOnCamera(asset.assetHash),
                                        isCopyingToVault: store.activeBackgroundCopyHash == asset.assetHash,
                                        isSelecting: isSelecting,
                                        isSelected: selectedHashes.contains(asset.assetHash),
                                        fixedSize: cellSize
                                    )
                                    .equatable()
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
                            } header: {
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
                                .padding(.top, 8)
                                .frame(height: 28, alignment: .bottom)
                            }
                        }
                    }
                    .padding(.bottom, 20)
                    .onPreferenceChange(GridScrubFramesKey.self) { scrubFrameStore.frames = $0 }
                    .background(
                        ScrollViewScrubBridge(
                            isEnabled: isSelecting,
                            orderedHashes: isSelecting ? assets.map(\.assetHash) : [],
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

    // MARK: - Batch Download Bar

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
                            "Enable your camera's hotspot over Bluetooth to browse and download photos wirelessly.",
                            "通过蓝牙开启相机热点，一键自动连入无线相册。"
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }

            Section(lang.t("Camera Hotspot", "相机热点")) {
                if !bleManager.phase.isConnected {
                    HStack(spacing: 10) {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(lang.t("Bluetooth Not Connected", "蓝牙未连接相机"))
                                .font(.subheadline.weight(.medium))
                            Text(lang.t(
                                "Connect your camera in the Sync tab to enable its hotspot here.",
                                "在「同步」页连接相机蓝牙后，即可在此一键开启相机热点。"
                            ))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if bleManager.savedCameraID != nil {
                            Button(lang.t("Reconnect", "重连")) {
                                bleManager.reconnectSavedCamera()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 2)
                }
                CameraWifiControlRows(
                    bleManager: bleManager,
                    galleryStore: store,
                    lang: lang
                )
            }

            Section {
                Toggle(isOn: $store.sleepCameraAfterConnect) {
                    Label(
                        lang.t("Sleep Camera After Connect", "连接后相机休眠省电"),
                        systemImage: "moon.zzz"
                    )
                }
            } footer: {
                Text(lang.t(
                    "Turns off the camera screen and Live View sensor while keeping Wi-Fi active. Half-press the shutter anytime to wake.",
                    "仅保留 Wi-Fi 传输，自动关闭相机屏幕与传感器以降温省电；半按快门可随时瞬时唤醒。"
                ))
            }

            if !store.discoveredCameras.isEmpty {
                Section(lang.t("Nearby Cameras", "附近的相机")) {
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

private func isCameraHotspotOn(_ bleManager: BLEGeotagManager) -> Bool {
    switch bleManager.wifiJoinPhase {
    case .requestingCamera, .joiningHotspot, .connectingGallery, .connected:
        return true
    case .idle, .stopping, .failed:
        let st = bleManager.cameraWifiStatus?.state
        return st == .apReady || st == .starting
    }
}

/// Shared failure banner + two-line SSID/PSK copy & Settings fallback (never truncates password).
private struct WifiHotspotFallbackView: View {
    let message: String
    let status: GeotagProtocol.CameraWifiStatus?
    let lang: AppLanguage
    let onRetry: (() -> Void)?

    @State private var copiedPSK = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
                Spacer(minLength: 4)
                if let onRetry {
                    Button(lang.t("Retry", "重试"), action: onRetry)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
            }
            if let st = status, st.state == .apReady, !st.ssid.isEmpty, !st.psk.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("SSID: \(st.ssid)")
                            .font(.system(.caption, design: .monospaced))
                        Text("PSK: \(st.psk)")
                            .font(.system(.caption, design: .monospaced))
                    }
                    HStack(spacing: 10) {
                        Button {
                            UIPasteboard.general.string = st.psk
                            copiedPSK = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedPSK = false }
                        } label: {
                            HStack(spacing: 4) {
                                Spacer(minLength: 0)
                                Text(copiedPSK ? lang.t("Copied", "已复制") : lang.t("Copy Key", "复制密码"))
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)

                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Spacer(minLength: 0)
                                Text(lang.t("Settings", "设置"))
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                    }
                }
            }
        }
    }
}

/// Streamlined single-button BLE Camera Hotspot control shown in ConnectCameraListView.
struct CameraWifiControlRows: View {
    @ObservedObject var bleManager: BLEGeotagManager
    @ObservedObject var galleryStore: GalleryStore
    let lang: AppLanguage

    private var status: GeotagProtocol.CameraWifiStatus? { bleManager.cameraWifiStatus }
    private var isAPOn: Bool { isCameraHotspotOn(bleManager) }

    var body: some View {
        if bleManager.wifiJoinPhase.isBusy {
            HStack(spacing: 10) {
                ProgressView()
                Text(bleManager.wifiJoinPhase.label(in: lang))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                if bleManager.wifiJoinPhase != .stopping {
                    Button(lang.t("Cancel", "取消")) {
                        bleManager.cancelWifiJoinFlow()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        } else if isAPOn {
            if let st = status, st.state == .apReady, !st.ssid.isEmpty {
                let bandLabel = st.bandGHz == 2 ? "2.4 GHz" : "5 GHz"
                VStack(alignment: .leading, spacing: 2) {
                    Text(lang.t("Camera Hotspot Active", "相机热点已开启"))
                        .font(.subheadline.weight(.medium))
                    Text("\(st.ssid) · \(bandLabel) · \(st.ipAddress.isEmpty ? GalleryProtocol.defaultAPHost : st.ipAddress)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            if !galleryStore.connectionState.isConnected {
                Button {
                    bleManager.joinActiveCameraHotspot()
                } label: {
                    HStack {
                        Spacer(minLength: 0)
                        Text(lang.t("Connect to Camera Hotspot", "连接相机热点"))
                            .font(.body.weight(.semibold))
                        Spacer(minLength: 0)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!bleManager.phase.isConnected)
                .padding(.vertical, 4)
            }
            Button(role: .destructive) {
                bleManager.stopCameraWifiOverBLE()
            } label: {
                Label(
                    lang.t("Turn Off Camera Hotspot", "关闭相机热点"),
                    systemImage: "wifi.slash"
                )
            }
            .disabled(!bleManager.phase.isConnected)
        } else {
            Button {
                bleManager.enableCameraWifiAndConnect()
            } label: {
                HStack {
                    Spacer(minLength: 0)
                    Label(
                        lang.t("Enable Camera Hotspot", "开启相机热点"),
                        systemImage: "personalhotspot"
                    )
                    .font(.body.weight(.semibold))
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!bleManager.phase.isConnected)
            .padding(.vertical, 4)
        }

        if case .failed(let msg) = bleManager.wifiJoinPhase {
            WifiHotspotFallbackView(
                message: msg,
                status: status,
                lang: lang,
                onRetry: nil
            )
            .padding(.vertical, 2)
        }
    }
}
