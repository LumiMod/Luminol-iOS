import SwiftUI

/// Shared grid cell used across All Photos, Downloaded, Collections, and Collection Detail views.
struct LibraryGridCell: View, Equatable {
    let asset: LibraryAsset
    let thumbnail: UIImage?
    let isLiveOnCamera: Bool
    let isCopyingToVault: Bool
    let isSelecting: Bool
    let isSelected: Bool
    let fixedSize: CGFloat

    static func == (lhs: LibraryGridCell, rhs: LibraryGridCell) -> Bool {
        lhs.asset == rhs.asset
            && lhs.thumbnail === rhs.thumbnail
            && lhs.isLiveOnCamera == rhs.isLiveOnCamera
            && lhs.isCopyingToVault == rhs.isCopyingToVault
            && lhs.isSelecting == rhs.isSelecting
            && lhs.isSelected == rhs.isSelected
            && lhs.fixedSize == rhs.fixedSize
    }

    var body: some View {
        cellContent(side: fixedSize)
            .frame(width: fixedSize, height: fixedSize)
            .clipped()
    }

    @ViewBuilder
    private func cellContent(side: CGFloat) -> some View {
        ZStack {
            Color.white.opacity(0.06)

            if let thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: side, height: side)
                    .clipped()
            } else {
                Image(systemName: asset.mediaType.isVideo ? "video" : "photo")
                    .font(.title3)
                    .foregroundStyle(.secondary.opacity(0.45))
            }

            // Dim subtle cue when photo was removed from camera (local copy preserved)
            if asset.cameraStatus == .deletedOnCamera && asset.isLocallyAvailable {
                Color.black.opacity(0.12)
            }

            VStack {
                HStack(spacing: 4) {
                    if let badge = asset.mediaType.badgeText {
                        Text(badge)
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.68))
                            .foregroundStyle(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    if asset.isProtected && isLiveOnCamera {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 8))
                            .padding(3)
                            .background(Color.black.opacity(0.68))
                            .foregroundStyle(.yellow)
                            .clipShape(Circle())
                    }
                    Spacer()
                    if isSelecting {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.body)
                            .foregroundStyle(isSelected ? Color.accentColor : Color.white.opacity(0.85))
                            .shadow(radius: 2)
                    } else if asset.downloadedToPhotos {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                            .shadow(radius: 2)
                    } else if isCopyingToVault || asset.vaultCopyState == .queued {
                        ProgressView()
                            .scaleEffect(0.55)
                            .tint(.white)
                            .padding(3)
                            .background(Color.black.opacity(0.55))
                            .clipShape(Circle())
                    } else if asset.vaultCopyState == .ready {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.cyan)
                            .shadow(radius: 2)
                    }
                }
                Spacer()
                HStack(spacing: 4) {
                    if asset.hasGPS {
                        Image(systemName: "location.fill")
                            .font(.system(size: 9))
                            .padding(4)
                            .background(Color.black.opacity(0.62))
                            .foregroundStyle(.green)
                            .clipShape(Circle())
                    }
                    if asset.cameraStatus == .deletedOnCamera {
                        Image(systemName: "iphone")
                            .font(.system(size: 8, weight: .bold))
                            .padding(3)
                            .background(Color.orange.opacity(0.82))
                            .foregroundStyle(.black)
                            .clipShape(Circle())
                    }
                    Spacer()
                    if asset.isFavorited {
                        Image(systemName: "heart.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.red)
                            .shadow(color: .black.opacity(0.75), radius: 2)
                    }
                    if isLiveOnCamera && asset.lastSlotIndex == 1 {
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
}

/// Reusable two-step confirmation dialog + final irreversible alert for deleting photos on the camera SD card.
struct CameraDeleteConfirmationModifier: ViewModifier {
    @Binding var pendingDeleteAssets: [LibraryAsset]
    @State private var stepTwoAssets: [LibraryAsset] = []
    @State private var showStepTwoAlert = false
    let lang: AppLanguage
    let onConfirmedDelete: ([LibraryAsset]) -> Void

    private var isStepOnePresented: Binding<Bool> {
        Binding(
            get: { !pendingDeleteAssets.isEmpty && !showStepTwoAlert },
            set: { if !$0 && !showStepTwoAlert { pendingDeleteAssets = [] } }
        )
    }

    private var protectedCount: Int {
        pendingDeleteAssets.filter(\.isProtected).count
    }

    private var deletableAssets: [LibraryAsset] {
        pendingDeleteAssets.filter { !$0.isProtected }
    }

    private func summaryLine(for assets: [LibraryAsset]) -> String {
        guard let first = assets.first else { return "" }
        if assets.count == 1 {
            let pairNote = first.mediaType == .rawJpeg
                ? lang.t(" (both JPG & RAW)", "（包含 JPG 与 RAW）")
                : ""
            return "\(first.slotLabel) · \(first.primaryFileName)\(pairNote)"
        }
        let totalBytes = assets.reduce(Int64(0)) { $0 + Int64($1.jpgSize) + Int64($1.rawSize) }
        return lang.t(
            "\(assets.count) photos (\(formatByteCount64(totalBytes))) starting with \(first.primaryFileName)",
            "共 \(assets.count) 张照片（\(formatByteCount64(totalBytes))），含 \(first.primaryFileName) 等"
        )
    }

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                lang.t("Delete from Camera SD Card?", "从相机存储卡删除？"),
                isPresented: isStepOnePresented,
                titleVisibility: .visible
            ) {
                if !deletableAssets.isEmpty {
                    Button(
                        lang.t("Continue to Delete from Camera...", "继续删除相机原片..."),
                        role: .destructive
                    ) {
                        // P1-2: Snapshot chosen assets BEFORE SwiftUI dismisses Step 1 and clears pendingDeleteAssets.
                        let chosen = deletableAssets
                        stepTwoAssets = chosen
                        pendingDeleteAssets = []
                        DispatchQueue.main.async {
                            if !stepTwoAssets.isEmpty {
                                showStepTwoAlert = true
                            }
                        }
                    }
                }
                Button(lang.t("Cancel", "取消"), role: .cancel) {
                    pendingDeleteAssets = []
                }
            } message: {
                if deletableAssets.isEmpty {
                    Text(lang.t(
                        "Selected photo(s) are protected/locked on the camera and cannot be deleted.",
                        "所选照片已在相机中设为保护锁定，无法删除。"
                    ))
                } else {
                    let protNote = protectedCount > 0
                        ? lang.t("\n\(protectedCount) locked photo(s) will be skipped.", "\n将自动跳过 \(protectedCount) 张已加锁照片。")
                        : ""
                    Text("\(summaryLine(for: deletableAssets))\(protNote)")
                }
            }
            .alert(
                lang.t("Permanently Delete from Camera?", "确认永久删除相机原片？"),
                isPresented: $showStepTwoAlert
            ) {
                Button(lang.t("Cancel", "取消"), role: .cancel) {
                    stepTwoAssets = []
                    pendingDeleteAssets = []
                }
                Button(lang.t("Permanently Delete", "永久删除"), role: .destructive) {
                    let toDelete = stepTwoAssets
                    stepTwoAssets = []
                    pendingDeleteAssets = []
                    if !toDelete.isEmpty {
                        onConfirmedDelete(toDelete)
                    }
                }
            } message: {
                Text(lang.t(
                    "This will permanently erase \(summaryLine(for: stepTwoAssets)) from your camera's memory card. This cannot be undone.",
                    "这将从相机存储卡中永久擦除：\(summaryLine(for: stepTwoAssets))。此操作无法撤销。"
                ))
            }
    }
}

extension View {
    func cameraDeleteConfirmation(
        assets: Binding<[LibraryAsset]>,
        lang: AppLanguage,
        onConfirm: @escaping ([LibraryAsset]) -> Void
    ) -> some View {
        modifier(CameraDeleteConfirmationModifier(
            pendingDeleteAssets: assets,
            lang: lang,
            onConfirmedDelete: onConfirm
        ))
    }
}

/// Apple Photos–inspired Collections root view: Favorites hero card, 2-col custom collections,
/// and smart Utilities (Removed from Camera & Pending Copy Queue).
struct CollectionsView: View {
    @ObservedObject var store: GalleryStore
    let lang: AppLanguage

    @State private var showNewCollectionAlert = false
    @State private var newCollectionTitle = ""
    @State private var renameTarget: PhotoCollection? = nil
    @State private var renameText = ""
    @State private var deleteTarget: PhotoCollection? = nil

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    private var favoritesCollection: PhotoCollection? {
        store.collections.first(where: \.isFavorites)
    }

    private var userCollections: [PhotoCollection] {
        store.collections.filter { !$0.isFavorites }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                // Pinned Favorites hero card
                if let fav = favoritesCollection {
                    NavigationLink {
                        CollectionDetailView(store: store, source: .collection(fav.id), lang: lang)
                    } label: {
                        favoritesHeroCard(fav)
                    }
                    .buttonStyle(.plain)
                }

                // My Collections header + 2-column grid
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(lang.t("My Collections", "我的收藏集"))
                            .font(.headline)
                        Spacer()
                        Button {
                            newCollectionTitle = ""
                            showNewCollectionAlert = true
                        } label: {
                            Label(lang.t("New", "新建"), systemImage: "plus")
                                .font(.subheadline.weight(.medium))
                        }
                    }

                    if userCollections.isEmpty {
                        Button {
                            newCollectionTitle = ""
                            showNewCollectionAlert = true
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "folder.badge.plus")
                                    .font(.title2)
                                    .foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(lang.t("Create Your First Collection", "创建你的第一个收藏集"))
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(lang.t(
                                        "Group your favorite shots offline. Un-downloaded photos copy inside Luminol automatically.",
                                        "将喜欢的照片整理成专属收藏集；未下载的照片会自动拷贝一份保存在 App 内。"
                                    ))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .padding(14)
                            .background(Color(UIColor.secondarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                        .buttonStyle(.plain)
                    } else {
                        LazyVGrid(columns: columns, spacing: 14) {
                            ForEach(userCollections) { col in
                                NavigationLink {
                                    CollectionDetailView(store: store, source: .collection(col.id), lang: lang)
                                } label: {
                                    collectionCard(col)
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button {
                                        renameTarget = col
                                        renameText = col.title
                                    } label: {
                                        Label(lang.t("Rename", "重命名"), systemImage: "pencil")
                                    }
                                    Button(role: .destructive) {
                                        deleteTarget = col
                                    } label: {
                                        Label(lang.t("Delete Collection", "删除收藏集"), systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                }

                // Smart Utilities
                let deletedCount = store.cameraDeletedLocalAssets.count
                let pendingCount = store.pendingAutoCopyCount
                if deletedCount > 0 || pendingCount > 0 {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(lang.t("Utilities", "实用分类"))
                            .font(.headline)

                        VStack(spacing: 0) {
                            if deletedCount > 0 {
                                NavigationLink {
                                    CollectionDetailView(store: store, source: .cameraDeletedLocal, lang: lang)
                                } label: {
                                    utilityRow(
                                        icon: "iphone.and.arrow.forward",
                                        color: .orange,
                                        title: lang.t("Removed from Camera", "相机已删除（本地保留）"),
                                        count: deletedCount
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                            if deletedCount > 0 && pendingCount > 0 {
                                Divider().padding(.leading, 48)
                            }
                            if pendingCount > 0 {
                                NavigationLink {
                                    CollectionDetailView(store: store, source: .pendingAutoCopy, lang: lang)
                                } label: {
                                    utilityRow(
                                        icon: "arrow.down.circle",
                                        color: .blue,
                                        title: lang.t("Pending Camera Copy", "等待从相机拷贝"),
                                        count: pendingCount
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .background(Color(UIColor.secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 80)
        }
        .alert(lang.t("New Collection", "新建收藏集"), isPresented: $showNewCollectionAlert) {
            TextField(lang.t("Collection Name", "收藏集名称"), text: $newCollectionTitle)
            Button(lang.t("Cancel", "取消"), role: .cancel) {}
            Button(lang.t("Create", "创建")) {
                let name = newCollectionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    _ = store.createCollection(title: name)
                }
            }
        }
        .alert(
            lang.t("Rename Collection", "重命名收藏集"),
            isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })
        ) {
            TextField(lang.t("Collection Name", "收藏集名称"), text: $renameText)
            Button(lang.t("Cancel", "取消"), role: .cancel) { renameTarget = nil }
            Button(lang.t("Save", "保存")) {
                if let target = renameTarget {
                    store.renameCollection(id: target.id, title: renameText)
                }
                renameTarget = nil
            }
        }
        .confirmationDialog(
            lang.t("Delete Collection?", "删除收藏集？"),
            isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }),
            titleVisibility: .visible
        ) {
            Button(lang.t("Delete Collection", "删除收藏集"), role: .destructive) {
                if let target = deleteTarget {
                    store.deleteCollection(id: target.id)
                }
                deleteTarget = nil
            }
            Button(lang.t("Cancel", "取消"), role: .cancel) { deleteTarget = nil }
        } message: {
            Text(lang.t(
                "Only the collection is removed. Your photos stay safe on your iPhone and camera.",
                "仅删除此收藏集分组，不会删除手机或相机中的任何照片。"
            ))
        }
    }

    private func favoritesHeroCard(_ col: PhotoCollection) -> some View {
        // P2-14: Use coverAssetHash pre-resolved in SQL by LibraryDatabase.loadCollections().
        let coverHash = col.coverAssetHash
        let coverImg = coverHash.flatMap { store.thumbnails[$0] }

        return HStack(spacing: 14) {
            ZStack {
                if let coverImg {
                    Image(uiImage: coverImg)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 72, height: 72)
                        .clipped()
                } else {
                    LinearGradient(
                        colors: [Color.red.opacity(0.28), Color.pink.opacity(0.18)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Image(systemName: "heart.fill")
                        .font(.title)
                        .foregroundStyle(.red)
                }
            }
            .frame(width: 72, height: 72)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .task(id: coverHash) {
                if let h = coverHash, let a = store.asset(for: h) {
                    store.requestThumbnailIfNeeded(for: a)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "heart.fill")
                        .font(.subheadline)
                        .foregroundStyle(.red)
                    Text(col.displayTitle(in: lang))
                        .font(.headline)
                        .foregroundStyle(.primary)
                }
                Text(lang.t("\(col.itemCount) items", "\(col.itemCount) 项"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(12)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private func collectionCard(_ col: PhotoCollection) -> some View {
        // P2-14: Use coverAssetHash pre-resolved in SQL by LibraryDatabase.loadCollections().
        let coverHash = col.coverAssetHash
        let coverImg = coverHash.flatMap { store.thumbnails[$0] }

        return VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                ZStack {
                    Color(UIColor.tertiarySystemGroupedBackground)
                    if let coverImg {
                        Image(uiImage: coverImg)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: geo.size.width, height: geo.size.width)
                            .clipped()
                    } else {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.title)
                            .foregroundStyle(.secondary.opacity(0.5))
                    }
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .task(id: coverHash) {
                if let h = coverHash, let a = store.asset(for: h) {
                    store.requestThumbnailIfNeeded(for: a)
                }
            }

            Text(col.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Text(lang.t("\(col.itemCount) items", "\(col.itemCount) 项"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func utilityRow(icon: String, color: Color, title: String, count: Int) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .foregroundStyle(color)
                .frame(width: 28)
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
            Spacer()
            Text("\(count)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

/// Shared multi-select action menu items used by `GalleryTabView` and `CollectionDetailView`.
struct BatchSelectionMenuContent: View {
    @ObservedObject var store: GalleryStore
    let selectedAssets: [LibraryAsset]
    let lang: AppLanguage
    var removalCollectionID: String? = nil
    let onAddToCollection: () -> Void
    let onRequestDelete: ([LibraryAsset]) -> Void
    let onClearSelection: () -> Void

    var body: some View {
        Button {
            store.downloadAndSave(assets: selectedAssets, format: .jpg, lang: lang)
            onClearSelection()
        } label: {
            Label(lang.t("Download JPG", "下载 JPG"), systemImage: "arrow.down.circle")
        }
        if selectedAssets.contains(where: { $0.mediaType == .rawJpeg }) {
            Button {
                store.downloadAndSave(assets: selectedAssets, format: .jpgAndRaw, lang: lang)
                onClearSelection()
            } label: {
                Label(lang.t("Download JPG + RAW", "下载 JPG + RAW"), systemImage: "square.stack.3d.down.right")
            }
        }
        if selectedAssets.contains(where: { $0.mediaType.hasRAW }) {
            Button {
                store.downloadAndSave(assets: selectedAssets, format: .rawOnly, lang: lang)
                onClearSelection()
            } label: {
                Label(lang.t("Download RAW (.RW2)", "仅下载 RAW (.RW2)"), systemImage: "doc.badge.arrow.up")
            }
        }
        Divider()
        Button {
            store.addAssets(selectedAssets, toCollection: PhotoCollection.favoritesID, lang: lang)
            onClearSelection()
        } label: {
            Label(lang.t("Add to Favorites", "加入个人收藏"), systemImage: "heart")
        }
        Button(action: onAddToCollection) {
            Label(lang.t("Add to Collection...", "放入收藏集..."), systemImage: "folder.badge.plus")
        }
        if let colID = removalCollectionID {
            Divider()
            Button(role: .destructive) {
                store.removeAssets(selectedAssets.map(\.assetHash), fromCollection: colID)
                onClearSelection()
            } label: {
                Label(lang.t("Remove from Collection", "移出此收藏集"), systemImage: "minus.circle")
            }
        }
        if store.connectionState.isConnected &&
            selectedAssets.contains(where: { store.isAssetLiveOnCamera($0.assetHash) }) {
            Divider()
            Button(role: .destructive) {
                onRequestDelete(selectedAssets.filter { store.isAssetLiveOnCamera($0.assetHash) })
            } label: {
                Label(lang.t("Delete from Camera", "删除相机原片"), systemImage: "trash")
            }
        }
    }
}

/// Shared single-cell context menu items used by `GalleryTabView` and `CollectionDetailView`.
struct AssetContextMenuContent: View {
    @ObservedObject var store: GalleryStore
    let asset: LibraryAsset
    let lang: AppLanguage
    var collection: PhotoCollection? = nil
    var onAddToCollection: (() -> Void)? = nil
    let onRequestDelete: (LibraryAsset) -> Void

    var body: some View {
        Button {
            _ = store.toggleFavorite(for: asset)
        } label: {
            Label(
                asset.isFavorited ? lang.t("Unfavorite", "取消收藏") : lang.t("Favorite", "收藏"),
                systemImage: asset.isFavorited ? "heart.slash" : "heart"
            )
        }

        if let onAddToCollection {
            Button(action: onAddToCollection) {
                Label(lang.t("Add to Collection...", "添加到收藏集..."), systemImage: "folder.badge.plus")
            }
        }

        Divider()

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

        if let col = collection {
            Divider()
            Button {
                store.setCollectionCover(id: col.id, assetHash: asset.assetHash)
            } label: {
                Label(lang.t("Set as Cover", "设为封面"), systemImage: "photo.badge.checkmark")
            }
            Button(role: .destructive) {
                store.removeAssets([asset.assetHash], fromCollection: col.id)
            } label: {
                Label(lang.t("Remove from Collection", "从收藏集移除"), systemImage: "minus.circle")
            }
        }

        if store.connectionState.isConnected && store.isAssetLiveOnCamera(asset.assetHash) {
            Divider()
            Button(role: .destructive) {
                onRequestDelete(asset)
            } label: {
                Label(lang.t("Delete from Camera", "删除相机原片"), systemImage: "trash")
            }
        }
    }
}

/// Sheet letting the user add 1 or multiple assets to Favorites or any custom collection.
struct AddToCollectionSheet: View {
    @ObservedObject var store: GalleryStore
    let assets: [LibraryAsset]
    let lang: AppLanguage

    @Environment(\.dismiss) private var dismiss
    @State private var showNewAlert = false
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        newName = ""
                        showNewAlert = true
                    } label: {
                        Label(lang.t("New Collection...", "新建收藏集..."), systemImage: "folder.badge.plus")
                    }
                }

                Section(lang.t("Choose Collection", "选择收藏集")) {
                    let memberSet: Set<String> = assets.count == 1 ? store.collectionIDs(for: assets[0].assetHash) : []
                    ForEach(store.collections) { col in
                        Button {
                            store.addAssets(assets, toCollection: col.id, lang: lang)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: col.isFavorites ? "heart.fill" : "rectangle.stack.fill")
                                    .foregroundStyle(col.isFavorites ? .red : .accentColor)
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(col.displayTitle(in: lang))
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                    Text(lang.t("\(col.itemCount) items", "\(col.itemCount) 项"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if memberSet.contains(col.id) {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.green)
                                }
                            }
                        }
                    }
                }

                if store.autoCopyOnFavorite && assets.contains(where: { !$0.isLocallyAvailable }) {
                    Section {
                        Text(lang.t(
                            "Un-downloaded photos will be copied inside Luminol automatically for offline viewing. They are NOT saved to Apple Photos until you tap Download.",
                            "未下载的照片会自动拷贝一份保存在 App 内供离线回看；只有点击「下载」才会存入系统相册。"
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle(lang.t("Add to Collection", "添加到收藏集"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(lang.t("Cancel", "取消")) { dismiss() }
                }
            }
            .alert(lang.t("New Collection", "新建收藏集"), isPresented: $showNewAlert) {
                TextField(lang.t("Collection Name", "收藏集名称"), text: $newName)
                Button(lang.t("Cancel", "取消"), role: .cancel) {}
                Button(lang.t("Create & Add", "创建并添加")) {
                    let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty {
                        let col = store.createCollection(title: clean)
                        store.addAssets(assets, toCollection: col.id, lang: lang)
                        dismiss()
                    }
                }
            }
        }
    }
}
