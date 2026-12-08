import SwiftUI

struct ViewerPresentation: Identifiable {
    let id = UUID()
    let items: [SMBEntry]
    let initialIndex: Int
    let folderPathForProgress: String?
}

struct FolderBrowserView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject private var settings = AppSettings.shared
    @StateObject private var viewModel: FolderBrowserViewModel

    let initialHighlightPath: String?

    @State private var viewerPresentation: ViewerPresentation?
    @State private var scrollTargetID: String?
    @State private var didApplyInitialHighlight = false
    @State private var toastMessage: String?

    init(server: SMBServer, share: String, path: String, initialHighlightPath: String? = nil) {
        self.initialHighlightPath = initialHighlightPath
        _viewModel = StateObject(
            wrappedValue: FolderBrowserViewModel(server: server, share: share, path: path)
        )
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                if let progress = viewModel.savedProgress,
                   !viewModel.isResumeBannerDismissed,
                   !viewModel.filteredMedia.isEmpty {
                    resumeBanner(progress)
                }

                statusHeaderBar

                contentBody
            }

            if let toastMessage {
                toastOverlay(toastMessage)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .padding(.bottom, 18)
            }
        }
        .navigationTitle(viewModel.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $viewModel.searchText, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "搜索当前目录图片或文件夹")
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if viewModel.isSyncing {
                    ProgressView()
                        .scaleEffect(0.85)
                }

                Menu {
                    Picker("筛选类型", selection: $viewModel.mediaFilter) {
                        ForEach(MediaFilter.allCases) { filter in
                            Text(filter.title).tag(filter)
                        }
                    }

                    Picker("排序方式", selection: $viewModel.sortOption) {
                        ForEach(SortOption.allCases) { option in
                            Label(option.title, systemImage: option.systemImage).tag(option)
                        }
                    }

                    Picker("网格列数", selection: $settings.gridColumns) {
                        ForEach(2...5, id: \.self) { cols in
                            Text("\(cols) 列").tag(cols)
                        }
                    }

                    Divider()

                    Button {
                        viewModel.toggleIncludeSubfolders(!viewModel.includeSubfolders)
                    } label: {
                        Label(
                            viewModel.includeSubfolders ? "恢复按文件夹分层" : "平铺包含子文件夹图片",
                            systemImage: viewModel.includeSubfolders ? "folder" : "square.grid.3x3.topleft.filled"
                        )
                    }

                    Button {
                        Task { await viewModel.syncFromSMB() }
                    } label: {
                        Label("重新扫描目录", systemImage: "arrow.clockwise")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .task {
            await viewModel.loadInitial()
            applyInitialHighlightIfNeeded()
        }
        .onChange(of: viewModel.rawEntries.count) { _ in
            applyInitialHighlightIfNeeded()
        }
        .navigationDestination(isPresented: $isSubfolderActive) {
            if let folder = selectedSubfolder {
                FolderBrowserView(
                    server: viewModel.server,
                    share: viewModel.share,
                    path: folder.path
                )
            }
        }
        .fullScreenCover(item: $viewerPresentation, onDismiss: {
            Task { await viewModel.refreshSavedProgress() }
        }) { presentation in
            FullScreenPhotoViewer(
                items: presentation.items,
                initialIndex: presentation.initialIndex,
                folderPathForProgress: presentation.folderPathForProgress
            )
            .environmentObject(store)
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        let folders = viewModel.filteredFolders
        let media = viewModel.filteredMedia

        if !viewModel.hasLoadedOnce && viewModel.isSyncing {
            VStack(spacing: 12) {
                ProgressView()
                Text(viewModel.includeSubfolders ? "正在递归扫描子文件夹..." : "正在读取 SMB 目录...")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let err = viewModel.errorMessage, folders.isEmpty && media.isEmpty {
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 40))
                    .foregroundStyle(.orange)
                Text("目录读取失败")
                    .font(.headline)
                Text(err)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
                Button("重试") {
                    Task { await viewModel.syncFromSMB() }
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if folders.isEmpty && media.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: viewModel.searchText.isEmpty ? "photo.on.rectangle.angled" : "magnifyingglass")
                    .font(.system(size: 42))
                    .foregroundStyle(.secondary)
                Text(viewModel.searchText.isEmpty ? "当前目录下没有支持的图片" : "没有匹配的图片或文件夹")
                    .font(.headline)
                if viewModel.mediaFilter != .all {
                    Button("清除筛选条件") {
                        viewModel.mediaFilter = .all
                    }
                    .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            MediaGridCollectionView(
                folders: folders,
                folderCovers: viewModel.folderCovers,
                folderChildCounts: viewModel.folderChildCounts,
                mediaItems: media,
                favoriteIDs: store.favoriteIDs,
                serverResolver: { _ in viewModel.server },
                columns: $settings.gridColumns,
                scrollToEntryID: $scrollTargetID,
                onSelectFolder: { folder in
                    selectedSubfolder = folder
                    isSubfolderActive = true
                },
                onSelectMedia: { index, _ in
                    viewerPresentation = ViewerPresentation(
                        items: media,
                        initialIndex: index,
                        folderPathForProgress: viewModel.includeSubfolders ? nil : viewModel.path
                    )
                },
                onToggleFavorite: { entry in
                    store.toggleFavorite(entry)
                },
                onSaveMedia: { entry in
                    saveFromContextMenu(entry)
                },
                onRefresh: {
                    await viewModel.syncFromSMB()
                }
            )
        }
    }

    @State private var selectedSubfolder: SMBEntry?
    @State private var isSubfolderActive = false

    private var statusHeaderBar: some View {
        HStack(spacing: 8) {
            if viewModel.includeSubfolders {
                Label("已展开子目录", systemImage: "square.stack.3d.up.fill")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.15), in: Capsule())
                    .foregroundStyle(.tint)
            }

            Text(summaryText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer()

            if viewModel.mediaFilter != .all {
                Button {
                    viewModel.mediaFilter = .all
                } label: {
                    HStack(spacing: 3) {
                        Text(viewModel.mediaFilter.title)
                        Image(systemName: "xmark.circle.fill")
                    }
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.15), in: Capsule())
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground).opacity(0.7))
    }

    private var summaryText: String {
        var parts: [String] = []
        let folderCount = viewModel.filteredFolders.count
        let mediaCount = viewModel.filteredMedia.count
        let gifCount = viewModel.filteredMedia.reduce(0) { $0 + ($1.isGIF ? 1 : 0) }
        if folderCount > 0 { parts.append("\(folderCount) 个文件夹") }
        if mediaCount > 0 {
            if gifCount > 0 {
                parts.append("\(mediaCount) 张图片（含 \(gifCount) GIF）")
            } else {
                parts.append("\(mediaCount) 张图片")
            }
        }
        return parts.isEmpty ? "/\(viewModel.share)/\(viewModel.path)" : parts.joined(separator: " · ")
    }

    private func resumeBanner(_ progress: FolderProgress) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "bookmark.fill")
                .foregroundStyle(.tint)
                .font(.subheadline)

            VStack(alignment: .leading, spacing: 1) {
                Text("上次看到第 \(progress.lastItemIndex + 1) 张")
                    .font(.caption.weight(.semibold))
                Text(progress.lastItemName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Button("继续") {
                jumpToProgress(progress)
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)

            Button {
                withAnimation { viewModel.isResumeBannerDismissed = true }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .padding(6)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.1))
    }

    private func jumpToProgress(_ progress: FolderProgress) {
        let media = viewModel.filteredMedia
        if let idx = media.firstIndex(where: { $0.path == progress.lastItemPath }) {
            scrollTargetID = media[idx].id
            viewerPresentation = ViewerPresentation(
                items: media,
                initialIndex: idx,
                folderPathForProgress: viewModel.includeSubfolders ? nil : viewModel.path
            )
        } else {
            showToast("上次浏览的图片不在当前筛选结果中")
        }
    }

    private func applyInitialHighlightIfNeeded() {
        guard !didApplyInitialHighlight,
              let targetPath = initialHighlightPath,
              !viewModel.filteredMedia.isEmpty else {
            return
        }
        if let found = viewModel.filteredMedia.first(where: { $0.path == targetPath }) {
            didApplyInitialHighlight = true
            scrollTargetID = found.id
        }
    }

    private func saveFromContextMenu(_ entry: SMBEntry) {
        showToast("正在下载原图...")
        Task {
            do {
                let url = try await MediaPipeline.shared.fullImageFileURL(for: entry, server: viewModel.server)
                try await PhotoLibrarySaver.saveFile(at: url, originalFilename: entry.name)
                showToast(entry.isGIF ? "已无损保存 GIF 到相册" : "已保存原图到相册")
            } catch {
                showToast(error.localizedDescription)
            }
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            toastMessage = text
        }
        Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            if toastMessage == text {
                withAnimation(.easeInOut(duration: 0.2)) {
                    toastMessage = nil
                }
            }
        }
    }

    private func toastOverlay(_ message: String) -> some View {
        Text(message)
            .font(.footnote.weight(.medium))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color.black.opacity(0.8), in: Capsule())
    }
}
