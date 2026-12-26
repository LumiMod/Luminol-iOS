import SwiftUI

enum CollectionDetailSource: Hashable {
    case collection(String)
    case cameraDeletedLocal
    case pendingAutoCopy
}

/// Detail grid for a Collection (Favorites / user album) or Smart Utility category.
struct CollectionDetailView: View {
    @ObservedObject var store: GalleryStore
    let source: CollectionDetailSource
    let lang: AppLanguage

    @State private var selectedViewerAsset: LibraryAsset? = nil
    @State private var isSelecting = false
    @State private var selectedHashes: Set<String> = []
    @State private var pendingDeleteAssets: [LibraryAsset] = []
    @State private var showAddToCollection = false
    @State private var scrubFrameStore = GridScrubFrameStore()

    private let gridColumns = [
        GridItem(.flexible(), spacing: 2),
        GridItem(.flexible(), spacing: 2),
        GridItem(.flexible(), spacing: 2)
    ]

    private var collection: PhotoCollection? {
        if case .collection(let id) = source {
            return store.collections.first(where: { $0.id == id })
        }
        return nil
    }

    private var displayAssets: [LibraryAsset] {
        switch source {
        case .collection(let id):
            return store.assets(inCollection: id)
        case .cameraDeletedLocal:
            return store.cameraDeletedLocalAssets
        case .pendingAutoCopy:
            return store.pendingAutoCopyAssets
        }
    }

    private var title: String {
        switch source {
        case .collection:
            return collection?.displayTitle(in: lang) ?? lang.t("Collection", "收藏集")
        case .cameraDeletedLocal:
            return lang.t("Removed from Camera", "相机已删除")
        case .pendingAutoCopy:
            return lang.t("Pending Copy", "等待拷贝")
        }
    }

    private var selectedAssets: [LibraryAsset] {
        displayAssets.filter { selectedHashes.contains($0.assetHash) }
    }

    var body: some View {
        Group {
            if displayAssets.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: emptyIcon)
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text(lang.t("No photos here yet", "这里还没有照片"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    if case .cameraDeletedLocal = source {
                        Text(lang.t(
                            "These photos were deleted from your camera, but your local copies and collection entries remain safely on your iPhone.",
                            "这些照片已从相机存储卡删除，但手机本地副本与收藏记录仍安全保留。"
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                    } else if case .pendingAutoCopy = source {
                        Text(lang.t(
                            "Connect your camera to automatically copy these favorited photos inside Luminol.",
                            "连接相机后，这些已收藏的未下载照片将自动拷贝一份保存在 App 内。"
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                    }

                    LazyVGrid(columns: gridColumns, spacing: 2) {
                        ForEach(displayAssets) { asset in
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
                                    selectedViewerAsset = asset
                                }
                            }
                            .conditionalContextMenu(enabled: !isSelecting) {
                                cellContextMenu(for: asset)
                            }
                        }
                    }
                    .padding(.top, 6)
                    .padding(.bottom, 84)
                    .onPreferenceChange(GridScrubFramesKey.self) { scrubFrameStore.frames = $0 }
                    .background(
                        ScrollViewScrubBridge(
                            isEnabled: isSelecting,
                            orderedHashes: displayAssets.map(\.assetHash),
                            frameStore: scrubFrameStore,
                            selectedHashes: $selectedHashes
                        )
                    )
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if let col = collection {
                    Menu {
                        ForEach(CollectionSortMode.allCases) { mode in
                            Button {
                                store.updateCollectionSort(id: col.id, mode: mode)
                            } label: {
                                if col.sortMode == mode {
                                    Label(mode.title(in: lang), systemImage: "checkmark")
                                } else {
                                    Text(mode.title(in: lang))
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down.circle")
                    }
                }
                if !displayAssets.isEmpty {
                    if isSelecting {
                        let allHashes = Set(displayAssets.map(\.assetHash))
                        let allPicked = !allHashes.isEmpty && allHashes.isSubset(of: selectedHashes)
                        Button(allPicked ? lang.t("None", "全不选") : lang.t("All", "全选")) {
                            if allPicked {
                                selectedHashes.removeAll()
                            } else {
                                selectedHashes = allHashes
                            }
                        }
                    }
                    Button(isSelecting ? lang.t("Cancel", "取消") : lang.t("Select", "选择")) {
                        isSelecting.toggle()
                        if !isSelecting { selectedHashes.removeAll() }
                    }
                }
            }
        }
        .overlay(alignment: .bottom) {
            if isSelecting {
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
                    .padding(.bottom, 10)
                } else {
                    selectionBar
                        .padding(.bottom, 10)
                }
            }
        }
        .fullScreenCover(item: $selectedViewerAsset) { asset in
            PhotoViewerView(
                store: store,
                items: displayAssets,
                initialHash: asset.assetHash,
                lang: lang,
                allowLiveJump: false
            )
        }
        .sheet(isPresented: $showAddToCollection) {
            AddToCollectionSheet(store: store, assets: selectedAssets, lang: lang)
        }
        .onChange(of: isSelecting) { selecting in
            if !selecting {
                scrubFrameStore.frames.removeAll(keepingCapacity: false)
            }
        }
        .cameraDeleteConfirmation(assets: $pendingDeleteAssets, lang: lang) { toDelete in
            Task {
                _ = await store.deleteFromCamera(assets: toDelete, mask: .all, lang: lang)
                selectedHashes.removeAll()
                isSelecting = false
            }
        }
    }

    private var emptyIcon: String {
        switch source {
        case .collection:
            return collection?.isFavorites == true ? "heart" : "photo.on.rectangle.angled"
        case .cameraDeletedLocal:
            return "iphone"
        case .pendingAutoCopy:
            return "arrow.down.circle"
        }
    }

    @ViewBuilder
    private func cellContextMenu(for asset: LibraryAsset) -> some View {
        Button {
            _ = store.toggleFavorite(for: asset)
        } label: {
            Label(
                asset.isFavorited ? lang.t("Unfavorite", "取消收藏") : lang.t("Favorite", "收藏"),
                systemImage: asset.isFavorited ? "heart.slash" : "heart"
            )
        }

        // Default 1-tap JPG download (zero confirmation)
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

        if store.connectionState.isConnected && store.cameraSupportsDelete && store.isAssetLiveOnCamera(asset.assetHash) {
            Divider()
            Button(role: .destructive) {
                pendingDeleteAssets = [asset]
            } label: {
                Label(lang.t("Delete from Camera", "删除相机原片"), systemImage: "trash")
            }
        }
    }

    private var selectionBar: some View {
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

                // 2. Batch Collect (Favorites / Collection)
                Menu {
                    Button {
                        store.addAssets(selectedAssets, toCollection: PhotoCollection.favoritesID, lang: lang)
                        isSelecting = false
                        selectedHashes.removeAll()
                    } label: {
                        Label(lang.t("Add to Favorites", "加入个人收藏"), systemImage: "heart.fill")
                    }
                    Button {
                        showAddToCollection = true
                    } label: {
                        Label(lang.t("Add to Collection...", "放入收藏集..."), systemImage: "folder.badge.plus")
                    }
                    if let col = collection {
                        Divider()
                        Button(role: .destructive) {
                            store.removeAssets(Array(selectedHashes), fromCollection: col.id)
                            isSelecting = false
                            selectedHashes.removeAll()
                        } label: {
                            Label(lang.t("Remove from Collection", "移出此收藏集"), systemImage: "minus.circle")
                        }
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
}
