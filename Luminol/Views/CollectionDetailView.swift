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
        let currentAssets = displayAssets
        let currentSelected = currentAssets.filter { selectedHashes.contains($0.assetHash) }
        Group {
            if currentAssets.isEmpty {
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
                GeometryReader { outerGeo in
                    let cellSize = max(1, floor((outerGeo.size.width - 4) / 3))
                    let exactColumns = Array(repeating: GridItem(.fixed(cellSize), spacing: 2), count: 3)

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

                        LazyVGrid(columns: exactColumns, alignment: .leading, spacing: 2) {
                            ForEach(currentAssets) { asset in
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
                                        selectedViewerAsset = asset
                                    }
                                }
                                .conditionalContextMenu(enabled: !isSelecting) {
                                    AssetContextMenuContent(
                                        store: store,
                                        asset: asset,
                                        lang: lang,
                                        collection: collection,
                                        onRequestDelete: { pendingDeleteAssets = [$0] }
                                    )
                                }
                            }
                        }
                        .padding(.top, 6)
                        .padding(.bottom, 20)
                        .onPreferenceChange(GridScrubFramesKey.self) { scrubFrameStore.frames = $0 }
                        .background(
                            ScrollViewScrubBridge(
                                isEnabled: isSelecting,
                                orderedHashes: isSelecting ? currentAssets.map(\.assetHash) : [],
                                frameStore: scrubFrameStore,
                                selectedHashes: $selectedHashes
                            )
                        )
                    }
                }
            }
        }
        .navigationTitle(
            isSelecting
                ? (currentSelected.isEmpty
                    ? lang.t("Select Photos", "选择照片")
                    : lang.t("\(currentSelected.count) Selected", "已选 \(currentSelected.count) 张"))
                : title
        )
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: store.catalogVersion) {
            let valid = Set(currentAssets.map(\.assetHash))
            if !selectedHashes.isEmpty {
                selectedHashes.formIntersection(valid)
            }
            if valid.isEmpty && isSelecting {
                isSelecting = false
                selectedHashes.removeAll()
            }
        }
        .toolbar {
            if isSelecting {
                ToolbarItem(placement: .topBarLeading) {
                    HStack(spacing: 12) {
                        Button(lang.t("Cancel", "取消")) {
                            isSelecting = false
                            selectedHashes.removeAll()
                        }
                        if !currentAssets.isEmpty {
                            let allHashes = Set(currentAssets.map(\.assetHash))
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
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !isSelecting, let col = collection {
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
                if isSelecting {
                    Menu {
                        BatchSelectionMenuContent(
                            store: store,
                            selectedAssets: currentSelected,
                            lang: lang,
                            removalCollectionID: collection?.id,
                            onAddToCollection: { showAddToCollection = true },
                            onRequestDelete: { pendingDeleteAssets = $0 },
                            onClearSelection: {
                                isSelecting = false
                                selectedHashes.removeAll()
                            }
                        )
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .disabled(currentSelected.isEmpty)
                } else if !currentAssets.isEmpty {
                    Button(lang.t("Select", "选择")) {
                        isSelecting = true
                    }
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
        .onChange(of: isSelecting) { _, selecting in
            if !selecting {
                scrubFrameStore.frames.removeAll(keepingCapacity: false)
            }
        }
        .cameraDeleteConfirmation(assets: $pendingDeleteAssets, lang: lang) { toDelete in
            Task {
                let deleted = await store.deleteFromCamera(assets: toDelete, mask: .all, slotFilter: .all, lang: lang)
                if !deleted.isEmpty {
                    selectedHashes.removeAll()
                    isSelecting = false
                }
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
}
