import SwiftUI

/// Main Gallery tab: LAN/AP auto-discovery, BUDP fast connection, SD1/SD2 filterable
/// date-grouped photo grid, multi-select batch download, and full-screen streaming viewer.
struct GalleryTabView: View {
    @EnvironmentObject private var bleManager: BLEGeotagManager
    @StateObject private var store = GalleryStore.shared

    @State private var selectedViewerItem: CameraPhotoItem? = nil
    @State private var isSelecting = false
    @State private var selectedKeys: Set<String> = []
    @State private var showBatchDownloadOptions = false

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

    var body: some View {
        NavigationStack {
            Group {
                if store.connectionState.isConnected {
                    connectedGalleryBody
                } else {
                    disconnectedConnectView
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
                    } else if isSelecting && !selectedKeys.isEmpty {
                        selectionActionBar
                    }
                }
                .padding(.bottom, 10)
            }
            .fullScreenCover(item: $selectedViewerItem) { item in
                PhotoViewerView(
                    store: store,
                    items: store.filteredItems,
                    initialKey: item.cacheKey,
                    lang: lang
                )
            }
            .confirmationDialog(
                lang.t("Download \(selectedKeys.count) Selected", "下载已选 \(selectedKeys.count) 张"),
                isPresented: $showBatchDownloadOptions,
                titleVisibility: .visible
            ) {
                let picked = store.filteredItems.filter { selectedKeys.contains($0.cacheKey) }
                Button(lang.t("Download JPEG / Video", "下载原图 JPEG / 视频")) {
                    store.downloadAndSave(items: picked, preferRAW: false, lang: lang)
                    isSelecting = false
                    selectedKeys.removeAll()
                }
                if picked.contains(where: { $0.mediaType.hasRAW }) {
                    Button(lang.t("Download RAW (.RW2)", "下载原图 RAW (.RW2)")) {
                        store.downloadAndSave(items: picked, preferRAW: true, lang: lang)
                        isSelecting = false
                        selectedKeys.removeAll()
                    }
                }
                Button(lang.t("Cancel", "取消"), role: .cancel) {}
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
        if store.connectionState.isConnected {
            ToolbarItem(placement: .topBarLeading) {
                Button(isSelecting ? lang.t("Cancel", "取消") : lang.t("Select", "选择")) {
                    isSelecting.toggle()
                    if !isSelecting { selectedKeys.removeAll() }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        Task { await store.reloadCatalog(forceRescan: true) }
                    } label: {
                        Label(lang.t("Refresh Photos", "刷新照片列表"), systemImage: "arrow.clockwise")
                    }
                    Button {
                        store.toggleHighSpeedMode()
                    } label: {
                        Label(
                            lang.t("High-Speed Transfer", "切换高速传输"),
                            systemImage: "bolt.circle"
                        )
                    }
                    Divider()
                    Button(role: .destructive) {
                        isSelecting = false
                        selectedKeys.removeAll()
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
                    store.discoverCameras()
                } label: {
                    Label(lang.t("Scan", "搜索"), systemImage: "wifi")
                }
            }
        }
    }

    // MARK: - Disconnected / Discovery View

    private var disconnectedConnectView: some View {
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

    // MARK: - Connected Album Grid

    private var connectedGalleryBody: some View {
        VStack(spacing: 0) {
            statusAndFilterHeader

            if store.isLoadingList && store.items.isEmpty {
                Spacer()
                ProgressView(lang.t("Loading camera catalog...", "正在加载相机相册目录..."))
                Spacer()
            } else if store.filteredItems.isEmpty {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text(lang.t("No matching photos", "暂无符合条件的照片"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14, pinnedViews: []) {
                        ForEach(groupedByDate, id: \.dateTitle) { group in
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
                                    ForEach(group.items) { item in
                                        GalleryGridCell(
                                            item: item,
                                            thumbnail: store.thumbnails[item.cacheKey],
                                            hasGPS: item.knownHasGPS || (store.metadataByKey[item.cacheKey]?.hasGPS == true),
                                            isSaved: store.savedKeys.contains(item.cacheKey),
                                            isSelecting: isSelecting,
                                            isSelected: selectedKeys.contains(item.cacheKey)
                                        )
                                        .onAppear {
                                            store.requestThumbnailIfNeeded(for: item)
                                        }
                                        .onTapGesture {
                                            if isSelecting {
                                                if selectedKeys.contains(item.cacheKey) {
                                                    selectedKeys.remove(item.cacheKey)
                                                } else {
                                                    selectedKeys.insert(item.cacheKey)
                                                }
                                            } else {
                                                selectedViewerItem = item
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.bottom, 80)
                }
                .refreshable {
                    await store.reloadCatalog(forceRescan: true)
                }
            }
        }
    }

    private var statusAndFilterHeader: some View {
        VStack(spacing: 8) {
            if case .connected(let host, let model, _, let highSpeed) = store.connectionState {
                HStack(spacing: 8) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 8, height: 8)
                    Text(bleManager.debugMode ? "\(model) · \(host)" : model)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    if !store.filteredItems.isEmpty {
                        Text(lang.t("\(store.filteredItems.count) items", "共 \(store.filteredItems.count) 项"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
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
                .padding(.bottom, store.hasBothSlots ? 0 : 6)
            }

            if store.hasBothSlots {
                Picker("Slot", selection: $store.slotFilter) {
                    ForEach(GallerySlotFilter.allCases) { s in
                        Text(s.title(in: lang)).tag(s)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }

            Divider()
        }
        .background(Color(UIColor.systemBackground))
    }

    private var groupedByDate: [(dateTitle: String, items: [CameraPhotoItem])] {
        var order: [String] = []
        var dict: [String: [CameraPhotoItem]] = [:]
        for it in store.filteredItems {
            let key = Self.dayHeaderFmt.string(from: it.captureDate)
            if dict[key] == nil {
                order.append(key)
                dict[key] = []
            }
            dict[key]?.append(it)
        }
        return order.map { ($0, dict[$0] ?? []) }
    }

    // MARK: - Selection & Batch Download Bars

    private var selectionActionBar: some View {
        HStack(spacing: 14) {
            Text(lang.t("\(selectedKeys.count) selected", "已选 \(selectedKeys.count) 项"))
                .font(.subheadline.weight(.semibold))
            Spacer()
            Button {
                showBatchDownloadOptions = true
            } label: {
                Label(lang.t("Download", "批量下载"), systemImage: "arrow.down.circle.fill")
                    .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14))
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

private struct GalleryGridCell: View {
    let item: CameraPhotoItem
    let thumbnail: UIImage?
    let hasGPS: Bool
    let isSaved: Bool
    let isSelecting: Bool
    let isSelected: Bool

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.white.opacity(0.06)

                if let thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.width)
                        .clipped()
                } else {
                    Image(systemName: item.mediaType.isVideo ? "video" : "photo")
                        .font(.title3)
                        .foregroundStyle(.secondary.opacity(0.45))
                }

                // Top-left media badge (RAW / R+J / MP4)
                VStack {
                    HStack {
                        if let badge = item.mediaType.badgeText {
                            Text(badge)
                                .font(.system(size: 9, weight: .bold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Color.black.opacity(0.68))
                                .foregroundStyle(.white)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        Spacer()
                        if isSelecting {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.body)
                                .foregroundStyle(isSelected ? Color.accentColor : Color.white.opacity(0.85))
                                .shadow(radius: 2)
                        } else if isSaved {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                                .shadow(radius: 2)
                        }
                    }
                    Spacer()
                    HStack {
                        if hasGPS {
                            Image(systemName: "location.fill")
                                .font(.system(size: 9))
                                .padding(4)
                                .background(Color.black.opacity(0.62))
                                .foregroundStyle(.green)
                                .clipShape(Circle())
                        }
                        Spacer()
                        if item.slotIndex == 1 {
                            Text("SD2")
                                .font(.system(size: 8, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.black.opacity(0.62))
                                .foregroundStyle(.white.opacity(0.85))
                                .clipShape(RoundedRectangle(cornerRadius: 3))
                        }
                    }
                }
                .padding(5)

                if isSelected {
                    RoundedRectangle(cornerRadius: 2)
                        .stroke(Color.accentColor, lineWidth: 3)
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipped()
    }
}
