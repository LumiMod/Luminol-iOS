import SwiftUI
import UIKit

/// Full-screen streaming photo viewer with pinch-to-zoom, swipe paging, live progressive
/// BUDP preview, compact EXIF/GPS HUD, download options, and Info/Map inspector sheet.
struct PhotoViewerView: View {
    @ObservedObject var store: GalleryStore
    let items: [CameraPhotoItem]
    let lang: AppLanguage

    @State private var currentObjID: UInt32
    @State private var showChrome = true
    @State private var showInspector = false
    @State private var showDownloadOptions = false
    @State private var shareURL: URL? = nil
    @State private var isPreparingShare = false

    @Environment(\.dismiss) private var dismiss

    init(store: GalleryStore, items: [CameraPhotoItem], initialObjID: UInt32, lang: AppLanguage) {
        self.store = store
        self.items = items
        self.lang = lang
        self._currentObjID = State(initialValue: initialObjID)
    }

    private var currentItem: CameraPhotoItem? {
        items.first(where: { $0.objID == currentObjID }) ?? items.first
    }

    private var currentIndex: Int {
        items.firstIndex(where: { $0.objID == currentObjID }) ?? 0
    }

    private var currentMeta: PhotoExifMetadata? {
        guard let item = currentItem else { return nil }
        return store.metadataByID[item.objID]
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TabView(selection: $currentObjID) {
                ForEach(items) { item in
                    ZoomableStreamingPhotoPage(
                        image: store.previewImages[item.objID] ?? store.thumbnails[item.objID],
                        isPreviewLoaded: store.previewImages[item.objID] != nil,
                        isStreaming: store.streamingObjID == item.objID,
                        progress: store.streamingProgress,
                        speedMBps: store.lastSpeedMBps,
                        onSingleTap: {
                            withAnimation(.easeInOut(duration: 0.2)) { showChrome.toggle() }
                        }
                    )
                    .tag(item.objID)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()

            if showChrome {
                VStack(spacing: 0) {
                    topBar
                    Spacer()
                    if let dl = store.downloadTask {
                        downloadProgressPill(dl)
                            .padding(.bottom, 8)
                    }
                    bottomBar
                }
                .transition(.opacity)
            }
        }
        .statusBarHidden(!showChrome)
        .onAppear {
            if let it = currentItem {
                store.openViewerItem(it, in: items)
            }
        }
        .onChange(of: currentObjID) { _ in
            if let it = currentItem {
                store.openViewerItem(it, in: items)
            }
        }
        .onDisappear {
            store.closeViewer()
        }
        .sheet(isPresented: $showInspector) {
            if let it = currentItem {
                PhotoInspectorSheet(item: it, metadata: currentMeta, lang: lang)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }
        .sheet(isPresented: Binding(get: { shareURL != nil }, set: { if !$0 { shareURL = nil } })) {
            if let url = shareURL {
                ActivityShareSheet(items: [url])
            }
        }
        .confirmationDialog(
            lang.t("Download to Photos", "下载并保存到系统相册"),
            isPresented: $showDownloadOptions,
            titleVisibility: .visible
        ) {
            if let it = currentItem {
                if it.mediaType.hasJPEG {
                    Button(lang.t(
                        "Download JPEG (\(formatByteCount(it.jpgSize)))",
                        "下载原图 JPEG (\(formatByteCount(it.jpgSize)))"
                    )) {
                        store.downloadAndSave(items: [it], preferRAW: false, lang: lang)
                    }
                }
                if it.mediaType.hasRAW {
                    Button(lang.t(
                        "Download RAW (\(formatByteCount(it.rawSize)))",
                        "下载原图 RAW (\(formatByteCount(it.rawSize)))"
                    )) {
                        store.downloadAndSave(items: [it], preferRAW: true, lang: lang)
                    }
                }
                if it.mediaType.isVideo {
                    Button(lang.t(
                        "Download Video (\(formatByteCount(it.jpgSize)))",
                        "下载视频 (\(formatByteCount(it.jpgSize)))"
                    )) {
                        store.downloadAndSave(items: [it], preferRAW: false, lang: lang)
                    }
                }
            }
            Button(lang.t("Cancel", "取消"), role: .cancel) {}
        }
    }

    // MARK: - Top Chrome

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(10)
                    .background(.ultraThinMaterial)
                    .clipShape(Circle())
            }

            VStack(alignment: .leading, spacing: 2) {
                if let it = currentItem {
                    HStack(spacing: 6) {
                        Text(it.primaryFileName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                        if let badge = it.mediaType.badgeText {
                            Text(badge)
                                .font(.system(size: 10, weight: .bold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.85))
                                .foregroundStyle(.black)
                                .clipShape(Capsule())
                        }
                    }
                    Text("\(currentIndex + 1) / \(items.count)  ·  \(it.slotLabel)")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.75))
                }
            }

            Spacer()

            if store.streamingObjID == currentObjID {
                HStack(spacing: 6) {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(0.75)
                    if store.lastSpeedMBps > 0.1 {
                        Text(String(format: "%.1f MB/s", store.lastSpeedMBps))
                            .font(.system(.caption2, design: .monospaced).weight(.semibold))
                            .foregroundStyle(.green)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial)
                .clipShape(Capsule())
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .background(
            LinearGradient(
                colors: [Color.black.opacity(0.75), Color.black.opacity(0.0)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .top)
        )
    }

    // MARK: - Bottom EXIF HUD + Action Bar

    private var bottomBar: some View {
        VStack(spacing: 10) {
            if let meta = currentMeta, !meta.compactSummary.isEmpty || meta.hasGPS {
                Button {
                    showInspector = true
                } label: {
                    HStack(spacing: 8) {
                        if !meta.compactSummary.isEmpty {
                            Text(meta.compactSummary)
                                .font(.system(.caption, design: .monospaced).weight(.medium))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        if meta.hasGPS {
                            HStack(spacing: 3) {
                                Image(systemName: "location.fill")
                                    .font(.caption2)
                                Text(lang.t("Map", "地图"))
                                    .font(.caption2.weight(.semibold))
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.green.opacity(0.28))
                            .foregroundStyle(.green)
                            .clipShape(Capsule())
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(.ultraThinMaterial)
                    .clipShape(Capsule())
                }
            }

            HStack(spacing: 0) {
                Button {
                    showInspector = true
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: currentMeta?.hasGPS == true ? "info.circle.fill" : "info.circle")
                            .font(.title3)
                        Text(lang.t("Info & Map", "参数与位置"))
                            .font(.caption2)
                    }
                    .frame(maxWidth: .infinity)
                    .foregroundStyle(.white)
                }

                Button {
                    guard let it = currentItem else { return }
                    if it.mediaType == .rawJpeg {
                        showDownloadOptions = true
                    } else {
                        store.downloadAndSave(items: [it], preferRAW: it.mediaType == .raw, lang: lang)
                    }
                } label: {
                    VStack(spacing: 4) {
                        let isSaved = currentItem.map { store.savedObjIDs.contains($0.objID) } ?? false
                        Image(systemName: isSaved ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                            .font(.title3)
                            .foregroundStyle(isSaved ? .green : .white)
                        Text(isSaved ? lang.t("Saved", "已保存") : lang.t("Download", "下载原图"))
                            .font(.caption2)
                            .foregroundStyle(.white)
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(store.downloadTask != nil)

                Button {
                    guard let it = currentItem, !isPreparingShare else { return }
                    isPreparingShare = true
                    Task {
                        let url = await store.prepareShareFile(for: it)
                        isPreparingShare = false
                        shareURL = url
                    }
                } label: {
                    VStack(spacing: 4) {
                        if isPreparingShare {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: "square.and.arrow.up")
                                .font(.title3)
                        }
                        Text(lang.t("Share", "分享"))
                            .font(.caption2)
                    }
                    .frame(maxWidth: .infinity)
                    .foregroundStyle(.white)
                }
            }
            .padding(.top, 4)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
        .padding(.top, 14)
        .background(
            LinearGradient(
                colors: [Color.black.opacity(0.0), Color.black.opacity(0.82)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
        )
    }

    private func downloadProgressPill(_ dl: GalleryDownloadTaskState) -> some View {
        HStack(spacing: 10) {
            ProgressView(value: dl.fraction)
                .frame(width: 110)
                .tint(.green)
            Text(String(format: "%d%% · %.1f MB/s", Int(dl.fraction * 100), dl.speedMBps))
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.white)
            Button {
                store.cancelDownload()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .clipShape(Capsule())
    }
}

/// Zoomable + pannable photo canvas supporting smooth thumbnail-to-streaming transitions.
private struct ZoomableStreamingPhotoPage: View {
    let image: UIImage?
    let isPreviewLoaded: Bool
    let isStreaming: Bool
    let progress: Double
    let speedMBps: Double
    let onSingleTap: () -> Void

    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(scale)
                        .offset(offset)
                        .blur(radius: isPreviewLoaded ? 0 : 1.5)
                        .animation(.easeOut(duration: 0.16), value: isPreviewLoaded)
                        .gesture(
                            MagnificationGesture()
                                .onChanged { val in
                                    scale = max(1.0, min(5.0, lastScale * val))
                                }
                                .onEnded { _ in
                                    if scale <= 1.05 {
                                        withAnimation(.spring(response: 0.25)) {
                                            scale = 1.0
                                            offset = .zero
                                        }
                                        lastScale = 1.0
                                        lastOffset = .zero
                                    } else {
                                        lastScale = scale
                                    }
                                }
                        )
                        .simultaneousGesture(
                            DragGesture(minimumDistance: scale > 1.01 ? 0 : 1000)
                                .onChanged { val in
                                    guard scale > 1.01 else { return }
                                    offset = CGSize(
                                        width: lastOffset.width + val.translation.width,
                                        height: lastOffset.height + val.translation.height
                                    )
                                }
                                .onEnded { _ in
                                    lastOffset = offset
                                }
                        )
                        .onTapGesture(count: 2) {
                            withAnimation(.spring(response: 0.25)) {
                                if scale > 1.2 {
                                    scale = 1.0
                                    lastScale = 1.0
                                    offset = .zero
                                    lastOffset = .zero
                                } else {
                                    scale = 2.5
                                    lastScale = 2.5
                                }
                            }
                        }
                        .onTapGesture(count: 1) {
                            onSingleTap()
                        }
                } else {
                    VStack(spacing: 12) {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(1.2)
                        if isStreaming && progress > 0 {
                            Text("\(Int(progress * 100))%")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { onSingleTap() }
                }
            }
        }
    }
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
