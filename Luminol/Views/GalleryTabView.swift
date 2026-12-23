import SwiftUI

/// Main Gallery tab: LAN/AP auto-discovery, BUDP fast connection, SD1/SD2 filterable
/// date-grouped photo grid, multi-select batch download, and full-screen streaming viewer.
struct GalleryTabView: View {
    @EnvironmentObject private var bleManager: BLEGeotagManager
    @StateObject private var store = GalleryStore.shared

    @State private var selectedViewerItem: CameraPhotoItem? = nil
    @State private var isSelecting = false
    @State private var selectedIDs: Set<UInt32> = []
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
                    } else if isSelecting && !selectedIDs.isEmpty {
                        selectionActionBar
                    }
                }
                .padding(.bottom, 10)
            }
            .fullScreenCover(item: $selectedViewerItem) { item in
                PhotoViewerView(
                    store: store,
                    items: store.filteredItems,
                    initialObjID: item.objID,
                    lang: lang
                )
            }
            .confirmationDialog(
                lang.t("Download \(selectedIDs.count) Selected", "下载已选 \(selectedIDs.count) 张"),
                isPresented: $showBatchDownloadOptions,
                titleVisibility: .visible
            ) {
                let picked = store.filteredItems.filter { selectedIDs.contains($0.objID) }
                Button(lang.t("Download JPEG / Video", "下载原图 JPEG / 视频")) {
                    store.downloadAndSave(items: picked, preferRAW: false, lang: lang)
                    isSelecting = false
                    selectedIDs.removeAll()
                }
                if picked.contains(where: { $0.mediaType.hasRAW }) {
                    Button(lang.t("Download RAW (.RW2)", "下载原图 RAW (.RW2)")) {
                        store.downloadAndSave(items: picked, preferRAW: true, lang: lang)
                        isSelecting = false
                        selectedIDs.removeAll()
                    }
                }
                Button(lang.t("Cancel", "取消"), role: .cancel) {}
            }
            .onAppear {
                if !store.connectionState.isConnected && store.discoveredCameras.isEmpty {
                    store.discoverCameras()
                }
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
                    if !isSelecting { selectedIDs.removeAll() }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        Task { await store.reloadCatalog(forceRescan: true) }
                    } label: {
                        Label(lang.t("Rescan SD Cards", "重新扫描 SD 卡"), systemImage: "arrow.clockwise")
                    }
                    Button {
                        store.toggleHighSpeedMode()
                    } label: {
                        Label(
                            lang.t("Toggle High-Speed Wi-Fi", "切换高速 Wi-Fi 模式"),
                            systemImage: "bolt.horizontal.circle"
                        )
                    }
                    Divider()
                    Button(role: .destructive) {
                        isSelecting = false
                        selectedIDs.removeAll()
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
                    Image(systemName: "bolt.horizontal.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(lang.t("High-Speed BUDP Album", "BUDP 高速无线相册"))
                            .font(.headline)
                        Text(lang.t(
                            "Enable Luminol → iOS Gallery (galios.s5p) on your DC-S5, then join the same Wi-Fi or camera AP.",
                            "在相机开启 Luminol → iOS 相册（galios.s5p），手机与相机处于同一 Wi-Fi 或连接相机热点即可极速预览。"
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }

            Section(lang.t("Discovered Cameras (LAN / AP)", "发现的相机（局域网 / 热点）")) {
                if store.connectionState == .discovering {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(lang.t("Searching local network (:5589)...", "正在搜索局域网与热点 (:5589)..."))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } else if store.discoveredCameras.isEmpty {
                    HStack {
                        Text(lang.t("No cameras found yet", "暂未自动发现相机"))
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
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(cam.name)
                                            .font(.headline)
                                            .foregroundStyle(.primary)
                                        if cam.budpReady {
                                            Text("BUDP")
                                                .font(.system(size: 10, weight: .bold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.green.opacity(0.2))
                                                .foregroundStyle(.green)
                                                .clipShape(Capsule())
                                        }
                                    }
                                    Text("\(cam.host):\(cam.tcpPort) · SD1: \(cam.sd1Count) · SD2: \(cam.sd2Count)")
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }

            Section(lang.t("Direct Connect", "手动 / 热点直连")) {
                HStack {
                    TextField("192.168.54.1", text: $store.manualHost)
                        .keyboardType(.decimalPad)
                        .font(.system(.body, design: .monospaced))
                        .autocorrectionDisabled()
                    Button(lang.t("Connect", "连接")) {
                        store.connect(to: store.manualHost)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                Button {
                    store.connect(to: GalleryProtocol.defaultAPHost)
                } label: {
                    Label(
                        lang.t("Quick Connect Camera AP (192.168.54.1)", "一键连接相机独立热点 (192.168.54.1)"),
                        systemImage: "personalhotspot"
                    )
                }

                Toggle(
                    lang.t("Auto High-Speed Wi-Fi (8.5 MB/s BUDP)", "自动开启高速 Wi-Fi 模式 (8.5 MB/s BUDP)"),
                    isOn: $store.preferHighSpeed
                )
            }

            if case .connecting(let h) = store.connectionState {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(lang.t("Connecting to \(h)...", "正在连接 \(h)..."))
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
                                            thumbnail: store.thumbnails[item.objID],
                                            hasGPS: item.knownHasGPS || (store.metadataByID[item.objID]?.hasGPS == true),
                                            isSaved: store.savedObjIDs.contains(item.objID),
                                            isSelecting: isSelecting,
                                            isSelected: selectedIDs.contains(item.objID)
                                        )
                                        .onAppear {
                                            store.requestThumbnailIfNeeded(for: item)
                                        }
                                        .onTapGesture {
                                            if isSelecting {
                                                if selectedIDs.contains(item.objID) {
                                                    selectedIDs.remove(item.objID)
                                                } else {
                                                    selectedIDs.insert(item.objID)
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
            if case .connected(let host, let model, let budp, let highSpeed) = store.connectionState {
                HStack(spacing: 8) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 8, height: 8)
                    Text("\(model) · \(host)")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Spacer()
                    if budp {
                        Text(highSpeed ? "BUDP HS" : "BUDP")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.22))
                            .foregroundStyle(.green)
                            .clipShape(Capsule())
                    } else {
                        Text("TCP")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.22))
                            .foregroundStyle(.orange)
                            .clipShape(Capsule())
                    }
                    if store.lastSpeedMBps > 0.1 {
                        Text(String(format: "%.1f MB/s", store.lastSpeedMBps))
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
            }

            HStack(spacing: 8) {
                Picker("Slot", selection: $store.slotFilter) {
                    ForEach(GallerySlotFilter.allCases) { s in
                        Text(s.title(in: lang)).tag(s)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 185)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(GalleryMediaFilter.allCases) { f in
                            let active = store.mediaFilter == f
                            Button {
                                store.mediaFilter = f
                            } label: {
                                Text(f.title(in: lang))
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(active ? Color.accentColor : Color.white.opacity(0.1))
                                    .foregroundStyle(active ? .white : .secondary)
                                    .clipShape(Capsule())
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)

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
            Text(lang.t("\(selectedIDs.count) selected", "已选 \(selectedIDs.count) 项"))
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
                Text("\(dl.fileName) (\(dl.batchIndex)/\(dl.batchTotal))")
                    .font(.caption.weight(.semibold))
                Spacer()
                Text(String(format: "%.1f MB/s", dl.speedMBps))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.green)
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
