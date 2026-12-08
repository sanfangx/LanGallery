import SwiftUI
import UIKit

struct FavoritesView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject private var settings = AppSettings.shared

    @State private var navigationPath = NavigationPath()
    @State private var searchText = ""
    @State private var filter: FavoriteFilter = .all
    @State private var folderCovers: [String: SMBEntry] = [:]
    @State private var folderChildCounts: [String: Int] = [:]
    @State private var coverTask: Task<Void, Never>?
    @State private var viewerPresentation: ViewerPresentation?
    @State private var toastMessage: String?

    private var filteredFolders: [SMBEntry] {
        guard filter == .all || filter == .foldersOnly else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.favoriteFolders.filter { folder in
            if query.isEmpty { return true }
            return folder.name.lowercased().contains(query) || folder.path.lowercased().contains(query)
        }
    }

    private var filteredMedia: [SMBEntry] {
        guard filter != .foldersOnly else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.favoriteMedia.filter { entry in
            switch filter {
            case .all: break
            case .foldersOnly: return false
            case .staticOnly: guard entry.kind == .image else { return false }
            case .gifOnly: guard entry.kind == .gif else { return false }
            }
            if query.isEmpty { return true }
            return entry.name.lowercased().contains(query) || entry.path.lowercased().contains(query)
        }
    }

    var body: some View {
        NavigationStack(path: $navigationPath) {
            ZStack(alignment: .bottom) {
                Group {
                    if store.favorites.isEmpty {
                        emptyState
                    } else if filteredFolders.isEmpty && filteredMedia.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 40))
                                .foregroundStyle(.secondary)
                            Text("没有匹配的收藏项")
                                .font(.headline)
                            if filter != .all {
                                Button("查看全部收藏") {
                                    filter = .all
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        VStack(spacing: 0) {
                            summaryBar
                            MediaGridCollectionView(
                                folders: filteredFolders,
                                folderCovers: folderCovers,
                                folderChildCounts: folderChildCounts,
                                mediaItems: filteredMedia,
                                favoriteIDs: store.favoriteIDs,
                                serverResolver: { id in store.server(for: id) },
                                columns: $settings.gridColumns,
                                onSelectFolder: { folder in
                                    openFavoritedFolder(folder)
                                },
                                onSelectMedia: { idx, _ in
                                    viewerPresentation = ViewerPresentation(
                                        items: filteredMedia,
                                        initialIndex: idx
                                    )
                                },
                                onToggleFavorite: { entry in
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    let isNowFav = store.toggleFavorite(entry)
                                    if entry.isFolder {
                                        showToast(isNowFav ? "已收藏文件夹" : "已取消收藏文件夹")
                                    } else {
                                        showToast(isNowFav ? "已加入收藏" : "已移出收藏")
                                    }
                                },
                                onSaveMedia: { entry in
                                    saveEntry(entry)
                                },
                                onRefresh: {
                                    await loadFavoriteFolderCovers(allowRemoteDiscovery: true)
                                }
                            )
                        }
                    }
                }

                if let toastMessage {
                    Text(toastMessage)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.8), in: Capsule())
                        .padding(.bottom, 18)
                }
            }
            .navigationTitle("收藏")
            .searchable(text: $searchText, prompt: "搜索收藏的文件夹或图片")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Picker("筛选", selection: $filter) {
                            ForEach(FavoriteFilter.allCases) { f in
                                Text(f.title).tag(f)
                            }
                        }
                        Picker("网格列数", selection: $settings.gridColumns) {
                            ForEach(2...5, id: \.self) { cols in
                                Text("\(cols) 列").tag(cols)
                            }
                        }
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                    }
                }
            }
            .navigationDestination(for: LibraryRoute.self) { route in
                switch route {
                case .shareList(let server):
                    ShareListView(server: server)
                case .folder(let server, let share, let path):
                    FolderBrowserView(
                        server: server,
                        share: share,
                        path: path
                    )
                }
            }
            .fullScreenCover(item: $viewerPresentation) { presentation in
                FullScreenPhotoViewer(
                    items: presentation.items,
                    initialIndex: presentation.initialIndex
                )
                .environmentObject(store)
            }
            .task {
                await loadFavoriteFolderCovers(allowRemoteDiscovery: true)
            }
            .onChange(of: store.favoriteFolders.map(\.id)) { _ in
                Task { await loadFavoriteFolderCovers(allowRemoteDiscovery: true) }
            }
            .onDisappear {
                coverTask?.cancel()
                coverTask = nil
            }
        }
        .environment(\.openLibraryRoute) { route in
            navigationPath.append(route)
        }
    }

    private var summaryBar: some View {
        HStack(spacing: 8) {
            Text(summaryText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            if filter != .all {
                Button {
                    filter = .all
                } label: {
                    HStack(spacing: 3) {
                        Text(filter.title)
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
        if !filteredFolders.isEmpty {
            parts.append("\(filteredFolders.count) 个文件夹")
        }
        if !filteredMedia.isEmpty {
            parts.append("\(filteredMedia.count) 张图片")
        }
        return parts.joined(separator: " · ")
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "heart.circle")
                .font(.system(size: 54))
                .foregroundStyle(.secondary)
            Text("还没有收藏的内容")
                .font(.title3.weight(.semibold))
            Text("进入任意文件夹点击右上角红心、长按文件夹或图片卡片，或看图时点击红心即可加入收藏。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
    }

    private func openFavoritedFolder(_ folder: SMBEntry) {
        guard let server = store.server(for: folder.serverID) else {
            showToast("对应的 SMB 服务器配置已删除")
            return
        }
        coverTask?.cancel()
        navigationPath.append(
            LibraryRoute.folder(
                server: server,
                share: folder.share,
                path: folder.path
            )
        )
    }

    private func loadFavoriteFolderCovers(allowRemoteDiscovery: Bool) async {
        let folders = store.favoriteFolders
        guard !folders.isEmpty else { return }

        var uncached: [(SMBEntry, SMBServer)] = []
        for folder in folders {
            if let cachedCover = await AppDatabase.shared.fetchFirstCachedMedia(
                serverID: folder.serverID,
                share: folder.share,
                folderPath: folder.path
            ) {
                folderCovers[folder.id] = cachedCover
            } else if let server = store.server(for: folder.serverID) {
                uncached.append((folder, server))
            }

            if let count = await AppDatabase.shared.cachedChildCount(
                serverID: folder.serverID,
                share: folder.share,
                folderPath: folder.path
            ) {
                folderChildCounts[folder.id] = count
            }
        }

        guard allowRemoteDiscovery, !uncached.isEmpty else { return }
        coverTask?.cancel()
        let pending = uncached
        coverTask = Task { @MainActor in
            await withTaskGroup(of: (String, SMBEntry?, Int)?.self) { group in
                let maxConcurrent = 3
                var idx = 0

                func enqueueNext() {
                    guard idx < pending.count, !Task.isCancelled else { return }
                    let (folder, server) = pending[idx]
                    idx += 1
                    group.addTask {
                        if Task.isCancelled { return nil }
                        guard let result = try? await SMBService.shared.discoverFolderCover(
                            server: server,
                            share: folder.share,
                            folderPath: folder.path
                        ) else { return nil }
                        if Task.isCancelled { return nil }

                        await AppDatabase.shared.replaceCachedEntries(
                            result.directChildren,
                            serverID: server.id,
                            share: folder.share,
                            parentPath: folder.path
                        )

                        if let cover = result.cover {
                            _ = try? await MediaPipeline.shared.thumbnail(
                                for: cover,
                                server: server,
                                priority: .high
                            )
                        }
                        if Task.isCancelled { return nil }
                        return (folder.id, result.cover, result.directChildren.count)
                    }
                }

                for _ in 0..<min(maxConcurrent, pending.count) {
                    enqueueNext()
                }
                while let outcome = await group.next() {
                    if Task.isCancelled { break }
                    if let (folderID, cover, count) = outcome {
                        folderChildCounts[folderID] = count
                        if let cover {
                            folderCovers[folderID] = cover
                        }
                    }
                    enqueueNext()
                }
            }
        }
    }

    private func saveEntry(_ entry: SMBEntry) {
        guard let server = store.server(for: entry.serverID) else {
            showToast("对应的 SMB 服务器配置已删除")
            return
        }
        showToast("正在下载原图...")
        Task {
            do {
                let url = try await MediaPipeline.shared.fullImageFileURL(for: entry, server: server)
                try await PhotoLibrarySaver.saveFile(at: url, originalFilename: entry.name)
                showToast(entry.isGIF ? "已无损保存 GIF 到相册" : "已保存原图到相册")
            } catch {
                showToast(error.localizedDescription)
            }
        }
    }

    private func showToast(_ text: String) {
        withAnimation { toastMessage = text }
        Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            if toastMessage == text {
                withAnimation { toastMessage = nil }
            }
        }
    }
}
