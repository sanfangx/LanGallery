import SwiftUI

struct FavoritesView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject private var settings = AppSettings.shared

    @State private var searchText = ""
    @State private var mediaFilter: MediaFilter = .all
    @State private var viewerPresentation: ViewerPresentation?
    @State private var scrollTargetID: String?
    @State private var toastMessage: String?

    private var filteredEntries: [SMBEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.favorites
            .map(\.entry)
            .filter { entry in
                guard mediaFilter.matches(entry) else { return false }
                if query.isEmpty { return true }
                return entry.name.lowercased().contains(query) || entry.path.lowercased().contains(query)
            }
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                Group {
                    if store.favorites.isEmpty {
                        emptyState
                    } else if filteredEntries.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 40))
                                .foregroundStyle(.secondary)
                            Text("没有匹配的收藏图片")
                                .font(.headline)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        MediaGridCollectionView(
                            folders: [],
                            folderCovers: [:],
                            folderChildCounts: [:],
                            mediaItems: filteredEntries,
                            favoriteIDs: store.favoriteIDs,
                            serverResolver: { id in store.server(for: id) },
                            columns: $settings.gridColumns,
                            scrollToEntryID: $scrollTargetID,
                            onSelectFolder: { _ in },
                            onSelectMedia: { idx, _ in
                                viewerPresentation = ViewerPresentation(
                                    items: filteredEntries,
                                    initialIndex: idx,
                                    folderPathForProgress: nil
                                )
                            },
                            onToggleFavorite: { entry in
                                store.toggleFavorite(entry)
                            },
                            onSaveMedia: { entry in
                                saveEntry(entry)
                            },
                            onRefresh: nil
                        )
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
            .searchable(text: $searchText, prompt: "搜索收藏的图片")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Picker("筛选", selection: $mediaFilter) {
                            ForEach(MediaFilter.allCases) { f in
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
            .fullScreenCover(item: $viewerPresentation) { presentation in
                FullScreenPhotoViewer(
                    items: presentation.items,
                    initialIndex: presentation.initialIndex,
                    folderPathForProgress: nil
                )
                .environmentObject(store)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "heart.circle")
                .font(.system(size: 54))
                .foregroundStyle(.secondary)
            Text("还没有收藏的图片")
                .font(.title3.weight(.semibold))
            Text("看图时点击底部红心，或在网格中长按图片即可加入本地收藏夹。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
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
