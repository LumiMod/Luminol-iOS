import SwiftUI
import UIKit

/// Full-screen streaming photo viewer backed by a viewport-only `UIPageViewController`
/// (renders ONLY the visible photo + transient swipe neighbor, never all 1,000+ pages!)
/// with native `UIScrollView` pinch-to-zoom, live BUDP progressive preview, EXIF HUD, and Map inspector.
struct PhotoViewerView: View {
    @ObservedObject var store: GalleryStore
    let items: [CameraPhotoItem]
    let lang: AppLanguage

    @State private var currentIndex: Int
    @State private var showChrome = true
    @State private var showInspector = false
    @State private var showDownloadOptions = false
    @State private var shareURL: URL? = nil
    @State private var isPreparingShare = false
    @State private var dismissDragOffset: CGSize = .zero
    @State private var isDismissDragging = false

    @Environment(\.dismiss) private var dismiss

    init(store: GalleryStore, items: [CameraPhotoItem], initialKey: String, lang: AppLanguage) {
        self.store = store
        self.items = items
        self.lang = lang
        let idx = items.firstIndex(where: { $0.cacheKey == initialKey }) ?? 0
        self._currentIndex = State(initialValue: idx)
    }

    private var currentItem: CameraPhotoItem? {
        guard !items.isEmpty else { return nil }
        return items[max(0, min(items.count - 1, currentIndex))]
    }

    private var currentMeta: PhotoExifMetadata? {
        guard let item = currentItem else { return nil }
        return store.metadataByKey[item.cacheKey]
    }

    private var dismissDragProgress: CGFloat {
        min(1.0, max(0.0, dismissDragOffset.height / 240.0))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            ViewportPhotoPager(
                items: items,
                currentIndex: $currentIndex,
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
            if let it = currentItem {
                store.openViewerItem(it, in: items)
            }
        }
        .onChange(of: currentIndex) { _ in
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
        .sheet(
            isPresented: Binding(get: { shareURL != nil }, set: { if !$0 { shareURL = nil } }),
            onDismiss: {
                if let url = shareURL {
                    try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                    shareURL = nil
                }
            }
        ) {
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

            if let it = currentItem, store.streamingKey == it.cacheKey {
                HStack(spacing: 6) {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(0.75)
                    Text("\(Int(store.streamingProgress * 100))%")
                        .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        .foregroundStyle(.white)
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
                        let isSaved = currentItem.map { store.savedKeys.contains($0.cacheKey) } ?? false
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
                    let expectedKey = it.cacheKey
                    isPreparingShare = true
                    Task {
                        let url = await store.prepareShareFile(for: it)
                        isPreparingShare = false
                        if let url {
                            if currentItem?.cacheKey == expectedKey {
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

// MARK: - Viewport-Only UIPageViewController (O(1) memory even for 10,000+ photos!)

private struct ViewportPhotoPager: UIViewControllerRepresentable {
    let items: [CameraPhotoItem]
    @Binding var currentIndex: Int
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
        guard let visible = pvc.viewControllers?.first as? ZoomablePhotoPageController else { return }

        // Update the currently visible viewport page in-place when streaming preview finishes!
        if visible.pageIndex >= 0 && visible.pageIndex < items.count {
            let item = items[visible.pageIndex]
            let key = item.cacheKey
            let img = previewImages[key] ?? thumbnails[key]
            let isCrisp = previewImages[key] != nil
            visible.updateImage(img, isCrisp: isCrisp)
        }
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIGestureRecognizerDelegate {
        var parent: ViewportPhotoPager
        weak var pageViewController: UIPageViewController?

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
            // Begin interactive dismiss only on predominantly downward drags (never fight horizontal paging)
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
            let item = parent.items[index]
            let key = item.cacheKey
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
                  cur.pageIndex > 0 else { return nil }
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

/// Lightweight native `UIScrollView` zoom page — zero gesture conflicts with `UIPageViewController`
/// and immediately deallocated as soon as it scrolls off-screen!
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
        self.currentImage = img
        self.isCrisp = isCrisp
        if isViewLoaded {
            applyImage()
        }
    }

    private func applyImage() {
        imageView.image = currentImage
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
