import SwiftUI
import UIKit

/// Full-screen streaming & offline photo viewer backed by a viewport-only `UIPageViewController`
/// (O(1) memory even for 10,000+ photos) with pinch-to-zoom, swipe-to-dismiss, live BUDP progressive
/// preview, instant offline Vault/Photos rendering, 1-tap JPG download (+ optional JPG+RAW / RAW),
/// Favorites with auto-copy, and two-step confirmed camera deletion.
struct PhotoViewerView: View {
    @ObservedObject var store: GalleryStore
    let lang: AppLanguage
    let allowLiveJump: Bool

    @State private var viewerItems: [LibraryAsset]
    @State private var currentIndex: Int
    @State private var showChrome = true
    @State private var showInspector = false
    @State private var showAddToCollection = false
    @State private var pendingDeleteAssets: [LibraryAsset] = []
    @State private var shareURL: URL? = nil
    @State private var pendingCleanupShareURL: URL? = nil
    @State private var isPreparingShare = false
    @State private var dismissDragOffset: CGSize = .zero
    @State private var isDismissDragging = false
    @State private var pagerResetToken: Int = 0

    @Environment(\.dismiss) private var dismiss

    init(store: GalleryStore, items: [LibraryAsset], initialHash: String, lang: AppLanguage, allowLiveJump: Bool = false) {
        self.store = store
        self.lang = lang
        self.allowLiveJump = allowLiveJump
        self._viewerItems = State(initialValue: items)
        let idx = items.firstIndex(where: { $0.assetHash == initialHash }) ?? 0
        self._currentIndex = State(initialValue: idx)
    }

    private var currentAsset: LibraryAsset? {
        guard !viewerItems.isEmpty else { return nil }
        let raw = viewerItems[max(0, min(viewerItems.count - 1, currentIndex))]
        // Always read freshest state from store so heart/download/copy badges react immediately
        return store.asset(for: raw.assetHash) ?? raw
    }

    private var currentMeta: PhotoExifMetadata? {
        guard let asset = currentAsset else { return nil }
        return store.metadataByKey[asset.assetHash]
    }

    private var dismissDragProgress: CGFloat {
        min(1.0, max(0.0, dismissDragOffset.height / 240.0))
    }

    private var canDeleteCurrentOnCamera: Bool {
        guard let a = currentAsset else { return false }
        return store.connectionState.isConnected && store.isAssetLiveOnCamera(a.assetHash)
    }

    private func isCurrentImageHDR(for assetHash: String) -> Bool {
        store.previewImages[assetHash]?.isHighDynamicRange == true
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            ViewportPhotoPager(
                items: viewerItems,
                currentIndex: $currentIndex,
                resetToken: pagerResetToken,
                previewImages: store.previewImages,
                thumbnails: store.thumbnails,
                onSingleTap: {
                    withAnimation(.easeInOut(duration: 0.2)) { showChrome.toggle() }
                },
                onDismissDragChanged: { translation in
                    isDismissDragging = true
                    let dy = max(0, translation.height)
                    let dx = translation.width * 0.35
                    dismissDragOffset = CGSize(width: dx, height: dy)
                },
                onDismissDragEnded: { translation, velocity in
                    let shouldDismiss = translation.height > 110 || (translation.height > 30 && velocity.y > 650)
                    if shouldDismiss {
                        dismiss()
                    } else {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                            dismissDragOffset = .zero
                            isDismissDragging = false
                        }
                    }
                }
            )
            .scaleEffect(1.0 - dismissDragProgress * 0.22)
            .offset(dismissDragOffset)
            .ignoresSafeArea()

            if showChrome {
                VStack(spacing: 0) {
                    topBar
                    if allowLiveJump,
                       let newHash = store.latestArrivedAssetHash,
                       newHash != currentAsset?.assetHash,
                       let newest = store.allPhotosDisplayAssets.first(where: { $0.assetHash == newHash }) {
                        Button {
                            let updatedList = store.allPhotosDisplayAssets
                            viewerItems = updatedList
                            if let idx = updatedList.firstIndex(where: { $0.assetHash == newest.assetHash }) {
                                let indexChanged = (idx != currentIndex)
                                currentIndex = idx
                                pagerResetToken += 1
                                if !indexChanged {
                                    store.openViewerAsset(newest, in: updatedList)
                                }
                            }
                            store.clearLatestArrivedHint()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "camera.shutter.button")
                                    .font(.caption.weight(.semibold))
                                Text(lang.t("New photo · View", "新拍照片 · 点击查看"))
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(.ultraThinMaterial)
                            .clipShape(Capsule())
                        }
                        .padding(.top, 4)
                    }
                    Spacer()
                    if let msg = store.bannerMessage {
                        Text(msg)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial)
                            .clipShape(Capsule())
                            .padding(.bottom, 8)
                    }
                    if let dl = store.downloadTask {
                        downloadProgressPill(dl)
                            .padding(.bottom, 8)
                    }
                    bottomBar
                }
                .opacity(isDismissDragging ? max(0.0, 1.0 - dismissDragProgress * 2.5) : 1.0)
                .allowsHitTesting(!isDismissDragging)
                .transition(.opacity)
            }
        }
        .statusBarHidden(!showChrome)
        .onAppear {
            if let a = currentAsset {
                store.openViewerAsset(a, in: viewerItems)
            }
        }
        .onChange(of: currentIndex) {
            if let a = currentAsset {
                store.openViewerAsset(a, in: viewerItems)
            }
        }
        .onDisappear {
            store.closeViewer()
        }
        .sheet(isPresented: $showInspector) {
            if let a = currentAsset {
                let liveItem = a.toCameraPhotoItem(liveRef: store.liveRef(for: a.assetHash))
                PhotoInspectorSheet(item: liveItem, asset: a, metadata: currentMeta, lang: lang)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .task(id: a.assetHash) {
                        await store.refreshMissingStyleMetadataIfNeeded(for: a)
                    }
            }
        }
        .sheet(isPresented: $showAddToCollection) {
            if let a = currentAsset {
                AddToCollectionSheet(store: store, assets: [a], lang: lang)
            }
        }
        .sheet(
            isPresented: Binding(
                get: { shareURL != nil },
                set: { presented in
                    if !presented {
                        // P2-8: Preserve URL across SwiftUI dismissal so onDismiss always removes the temp dir.
                        if let url = shareURL {
                            pendingCleanupShareURL = url
                        }
                        shareURL = nil
                    }
                }
            ),
            onDismiss: {
                if let url = pendingCleanupShareURL ?? shareURL {
                    try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                }
                pendingCleanupShareURL = nil
                shareURL = nil
            }
        ) {
            if let url = shareURL {
                ActivityShareSheet(items: [url])
            }
        }
        .cameraDeleteConfirmation(assets: $pendingDeleteAssets, lang: lang) { toDelete in
            Task {
                let effSlot: GallerySlotFilter = allowLiveJump ? store.slotFilter : .all
                let deleted = Set(await store.deleteFromCamera(assets: toDelete, mask: .all, slotFilter: effSlot, lang: lang))
                guard !deleted.isEmpty else { return }
                let remaining = viewerItems.filter { item in
                    guard deleted.contains(item.assetHash) else { return true }
                    return !allowLiveJump && (store.asset(for: item.assetHash)?.isLocallyAvailable ?? item.isLocallyAvailable)
                }
                if remaining.isEmpty {
                    dismiss()
                } else {
                    viewerItems = remaining
                    let nextIdx = min(currentIndex, remaining.count - 1)
                    let indexChanged = (nextIdx != currentIndex)
                    currentIndex = nextIdx
                    pagerResetToken += 1
                    if !indexChanged, let next = currentAsset {
                        store.openViewerAsset(next, in: remaining)
                    }
                }
            }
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
                    .frame(width: 38, height: 38)
                    .background(.ultraThinMaterial)
                    .clipShape(Circle())
            }

            VStack(alignment: .leading, spacing: 2) {
                if let a = currentAsset {
                    HStack(spacing: 6) {
                        Text(a.primaryFileName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                        if let badge = a.mediaType.badgeText {
                            Text(badge)
                                .font(.system(size: 10, weight: .bold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.85))
                                .foregroundStyle(.black)
                                .clipShape(Capsule())
                        }
                        if isCurrentImageHDR(for: a.assetHash) {
                            Text("HDR")
                                .font(.system(size: 10, weight: .bold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Color.white.opacity(0.24))
                                .foregroundStyle(.white)
                                .clipShape(Capsule())
                        }
                        if a.isProtected && store.isAssetLiveOnCamera(a.assetHash) {
                            Image(systemName: "lock.fill")
                                .font(.caption2)
                                .foregroundStyle(.yellow)
                        }
                    }
                    HStack(spacing: 4) {
                        Text("\(currentIndex + 1) / \(viewerItems.count)  ·  \(a.slotLabel)")
                        if a.cameraStatus == .deletedOnCamera {
                            Text("· " + lang.t("Local Copy", "仅本地"))
                                .foregroundStyle(.orange)
                        } else if !store.isAssetLiveOnCamera(a.assetHash) && a.isLocallyAvailable {
                            Text("· " + lang.t("Offline", "离线可用"))
                                .foregroundStyle(.green)
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.75))
                }
            }

            Spacer()

            if let a = currentAsset, store.streamingKey == a.assetHash {
                HStack(spacing: 6) {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(0.75)
                    Text("\(Int(store.streamingProgress * 100))%")
                        .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial)
                .clipShape(Capsule())
            } else if let a = currentAsset {
                Menu {
                    Button {
                        showAddToCollection = true
                    } label: {
                        Label(lang.t("Add to Collection...", "添加到收藏集..."), systemImage: "folder.badge.plus")
                    }

                    if a.mediaType == .rawJpeg {
                        Divider()
                        Button {
                            store.downloadAndSave(assets: [a], format: .jpgAndRaw, lang: lang)
                        } label: {
                            Label(
                                lang.t("Download JPG + RAW", "下载 JPG + RAW"),
                                systemImage: "square.stack.3d.down.right"
                            )
                        }
                    }
                    if a.mediaType.hasRAW {
                        Button {
                            store.downloadAndSave(assets: [a], format: .rawOnly, lang: lang)
                        } label: {
                            Label(
                                lang.t("Download RAW (\(formatByteCount64(Int64(a.rawSize))))", "仅下载 RAW (\(formatByteCount64(Int64(a.rawSize))))"),
                                systemImage: "doc.badge.arrow.up"
                            )
                        }
                    }

                    if a.vaultCopyState == .ready && a.vaultRelPath != nil {
                        Divider()
                        Button(role: .destructive) {
                            store.removeLocalVaultCopy(for: a)
                        } label: {
                            Label(lang.t("Remove In-App Copy", "移除 App 本地副本"), systemImage: "iphone.slash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(.ultraThinMaterial)
                        .clipShape(Circle())
                }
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

    // MARK: - Bottom EXIF HUD + 5-Button Action Bar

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
                // 1. Info & Map
                Button {
                    showInspector = true
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: currentMeta?.hasGPS == true ? "info.circle.fill" : "info.circle")
                            .font(.title3)
                            .frame(height: 24)
                        Text(lang.t("Info", "参数"))
                            .font(.caption2)
                    }
                    .frame(maxWidth: .infinity)
                    .foregroundStyle(.white)
                }

                // 2. Favorite (auto-copies inside Luminol, NEVER pollutes Apple Photos!)
                Button {
                    guard let a = currentAsset else { return }
                    _ = store.toggleFavorite(for: a)
                } label: {
                    VStack(spacing: 4) {
                        let isFav = currentAsset?.isFavorited == true
                        let isCopying = currentAsset.map { store.activeBackgroundCopyHash == $0.assetHash } ?? false
                        ZStack {
                            Image(systemName: isFav ? "heart.fill" : "heart")
                                .font(.title3)
                                .foregroundStyle(isFav ? .red : .white)
                            if isCopying {
                                ProgressView()
                                    .scaleEffect(0.6)
                                    .tint(.white)
                                    .offset(x: 12, y: -10)
                            }
                        }
                        .frame(height: 24)
                        Text(isFav ? lang.t("Favorited", "已收藏") : lang.t("Favorite", "收藏"))
                            .font(.caption2)
                            .foregroundStyle(.white)
                    }
                    .frame(maxWidth: .infinity)
                }

                // 3. Default 1-Tap Download JPG (NO confirmation prompt!)
                Button {
                    guard let a = currentAsset else { return }
                    store.downloadAndSave(assets: [a], format: .jpg, lang: lang)
                } label: {
                    VStack(spacing: 4) {
                        let isSaved = currentAsset?.downloadedToPhotos == true
                        Image(systemName: isSaved ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                            .font(.title3)
                            .foregroundStyle(isSaved ? .green : .white)
                            .frame(height: 24)
                        Text(isSaved ? lang.t("Saved", "已保存") : lang.t("Download", "下载"))
                            .font(.caption2)
                            .foregroundStyle(.white)
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(store.downloadTask != nil)

                // 4. Share (offline or online)
                Button {
                    guard let a = currentAsset, !isPreparingShare else { return }
                    let expectedHash = a.assetHash
                    isPreparingShare = true
                    Task {
                        let url = await store.prepareShareFile(for: a)
                        isPreparingShare = false
                        if let url {
                            if currentAsset?.assetHash == expectedHash {
                                shareURL = url
                            } else {
                                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                            }
                        } else {
                            store.notifyBanner(lang.t("Failed to prepare file for sharing", "准备分享文件失败"))
                        }
                    }
                } label: {
                    VStack(spacing: 4) {
                        Group {
                            if isPreparingShare {
                                ProgressView()
                                    .scaleEffect(0.85)
                                    .tint(.white)
                            } else {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.title3)
                            }
                        }
                        .frame(height: 24)
                        Text(lang.t("Share", "分享"))
                            .font(.caption2)
                    }
                    .frame(maxWidth: .infinity)
                    .foregroundStyle(.white)
                }

                // 5. Delete from Camera (only active when online + camera supports delete)
                if canDeleteCurrentOnCamera {
                    Button {
                        guard let a = currentAsset else { return }
                        pendingDeleteAssets = [a]
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: "trash")
                                .font(.title3)
                                .foregroundStyle(currentAsset?.isProtected == true ? .gray : .red)
                                .frame(height: 24)
                            Text(lang.t("Delete", "删相机"))
                                .font(.caption2)
                                .foregroundStyle(.white)
                        }
                        .frame(maxWidth: .infinity)
                    }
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
            Text(lang.t("Saving \(Int(dl.fraction * 100))%", "保存中 \(Int(dl.fraction * 100))%"))
                .font(.caption2.weight(.medium))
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

// MARK: - Viewport-Only UIPageViewController (O(1) memory even for 10,000+ photos!)

private struct ViewportPhotoPager: UIViewControllerRepresentable {
    let items: [LibraryAsset]
    @Binding var currentIndex: Int
    let resetToken: Int
    let previewImages: [String: UIImage]
    let thumbnails: [String: UIImage]
    let onSingleTap: () -> Void
    let onDismissDragChanged: (CGSize) -> Void
    let onDismissDragEnded: (CGSize, CGPoint) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let pvc = UIPageViewController(
            transitionStyle: .scroll,
            navigationOrientation: .horizontal,
            options: [.interPageSpacing: 16]
        )
        pvc.view.backgroundColor = .clear
        pvc.dataSource = context.coordinator
        pvc.delegate = context.coordinator
        context.coordinator.pageViewController = pvc
        context.coordinator.lastResetToken = resetToken

        let dismissPan = UIPanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDismissPan(_:))
        )
        dismissPan.maximumNumberOfTouches = 1
        dismissPan.delegate = context.coordinator
        pvc.view.addGestureRecognizer(dismissPan)

        if !items.isEmpty {
            let safeIdx = max(0, min(items.count - 1, currentIndex))
            let vc = context.coordinator.makePage(at: safeIdx)
            pvc.setViewControllers([vc], direction: .forward, animated: false)
        }
        return pvc
    }

    func updateUIViewController(_ pvc: UIPageViewController, context: Context) {
        context.coordinator.parent = self

        // Reset visible page safely after an in-viewer camera deletion removes an item
        if context.coordinator.lastResetToken != resetToken {
            context.coordinator.lastResetToken = resetToken
            if !items.isEmpty {
                let safeIdx = max(0, min(items.count - 1, currentIndex))
                let vc = context.coordinator.makePage(at: safeIdx)
                pvc.setViewControllers([vc], direction: .forward, animated: false)
            }
            return
        }

        guard let visible = pvc.viewControllers?.first as? ZoomablePhotoPageController else { return }
        if visible.pageIndex >= 0 && visible.pageIndex < items.count {
            let key = items[visible.pageIndex].assetHash
            let img = previewImages[key] ?? thumbnails[key]
            let isCrisp = previewImages[key] != nil
            visible.updateImage(img, isCrisp: isCrisp)
        }
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIGestureRecognizerDelegate {
        var parent: ViewportPhotoPager
        weak var pageViewController: UIPageViewController?
        var lastResetToken: Int = 0

        init(_ parent: ViewportPhotoPager) {
            self.parent = parent
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let pvc = pageViewController,
                  let visible = pvc.viewControllers?.first as? ZoomablePhotoPageController,
                  visible.isAtMinimumZoom else {
                return false
            }
            let vel = pan.velocity(in: pvc.view.window ?? pvc.view)
            return vel.y > 0 && abs(vel.y) > abs(vel.x) * 1.15
        }

        @objc func handleDismissPan(_ pan: UIPanGestureRecognizer) {
            guard let hostView = pageViewController?.view else { return }
            let refView = hostView.window ?? hostView.superview ?? hostView
            let t = pan.translation(in: refView)
            let v = pan.velocity(in: refView)
            switch pan.state {
            case .began, .changed:
                parent.onDismissDragChanged(CGSize(width: t.x, height: t.y))
            case .ended:
                parent.onDismissDragEnded(CGSize(width: t.x, height: t.y), v)
            case .cancelled, .failed:
                parent.onDismissDragEnded(.zero, .zero)
            default:
                break
            }
        }

        func makePage(at index: Int) -> ZoomablePhotoPageController {
            let key = parent.items[index].assetHash
            let img = parent.previewImages[key] ?? parent.thumbnails[key]
            let isCrisp = parent.previewImages[key] != nil
            return ZoomablePhotoPageController(
                pageIndex: index,
                image: img,
                isCrisp: isCrisp,
                onSingleTap: parent.onSingleTap
            )
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerBefore viewController: UIViewController
        ) -> UIViewController? {
            guard let cur = viewController as? ZoomablePhotoPageController,
                  cur.pageIndex > 0,
                  cur.pageIndex - 1 < parent.items.count else { return nil }
            return makePage(at: cur.pageIndex - 1)
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerAfter viewController: UIViewController
        ) -> UIViewController? {
            guard let cur = viewController as? ZoomablePhotoPageController,
                  cur.pageIndex + 1 < parent.items.count else { return nil }
            return makePage(at: cur.pageIndex + 1)
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            didFinishAnimating finished: Bool,
            previousViewControllers: [UIViewController],
            transitionCompleted completed: Bool
        ) {
            guard completed,
                  let cur = pageViewController.viewControllers?.first as? ZoomablePhotoPageController else { return }
            if parent.currentIndex != cur.pageIndex {
                parent.currentIndex = cur.pageIndex
            }
        }
    }
}

/// Lightweight native `UIScrollView` zoom page — zero gesture conflicts with `UIPageViewController`.
private final class ZoomablePhotoPageController: UIViewController, UIScrollViewDelegate {
    let pageIndex: Int
    private var currentImage: UIImage?
    private var isCrisp: Bool
    private let onSingleTap: () -> Void

    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)

    init(pageIndex: Int, image: UIImage?, isCrisp: Bool, onSingleTap: @escaping () -> Void) {
        self.pageIndex = pageIndex
        self.currentImage = image
        self.isCrisp = isCrisp
        self.onSingleTap = onSingleTap
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    var isAtMinimumZoom: Bool {
        scrollView.zoomScale <= scrollView.minimumZoomScale + 0.02
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        scrollView.delegate = self
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 5.0
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.bouncesZoom = true
        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(scrollView)

        imageView.contentMode = .scaleAspectFit
        imageView.frame = scrollView.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        imageView.preferredImageDynamicRange = .high
        scrollView.addSubview(imageView)

        spinner.color = .white
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        applyImage()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if scrollView.zoomScale == 1.0 {
            imageView.frame = scrollView.bounds
        }
    }

    func updateImage(_ img: UIImage?, isCrisp: Bool) {
        if self.currentImage === img && self.isCrisp == isCrisp { return }
        let wasCrisp = self.isCrisp
        let hadImage = (self.currentImage != nil)
        self.currentImage = img
        self.isCrisp = isCrisp
        if isViewLoaded {
            let animateReveal = (img != nil) && ((!wasCrisp && isCrisp) || !hadImage)
            applyImage(animateReveal: animateReveal)
        }
    }

    private func applyImage(animateReveal: Bool = false) {
        if animateReveal {
            UIView.transition(
                with: imageView,
                duration: 0.16,
                options: [.transitionCrossDissolve, .allowUserInteraction],
                animations: { self.imageView.image = self.currentImage }
            )
        } else {
            imageView.image = currentImage
        }
        if currentImage == nil {
            spinner.startAnimating()
        } else {
            spinner.stopAnimating()
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    @objc private func handleSingleTap() {
        onSingleTap()
    }

    @objc private func handleDoubleTap(_ gr: UITapGestureRecognizer) {
        if scrollView.zoomScale > 1.05 {
            scrollView.setZoomScale(1.0, animated: true)
        } else {
            let pt = gr.location(in: imageView)
            let w = scrollView.bounds.width / 2.5
            let h = scrollView.bounds.height / 2.5
            scrollView.zoom(to: CGRect(x: pt.x - w / 2, y: pt.y - h / 2, width: w, height: h), animated: true)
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
