import SwiftUI

struct HistoryView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject private var settings = AppSettings.shared

    private enum Segment: String, CaseIterable, Identifiable {
        case folders = "断点续看"
        case photos = "最近图片"
        var id: String { rawValue }
    }

    @State private var navigationPath = NavigationPath()
    @State private var selectedSegment: Segment = .folders
    @State private var showingClearAlert = false
    @State private var viewerPresentation: ViewerPresentation?
    @State private var scrollTargetID: String?
    @State private var toastMessage: String?

    var body: some View {
        NavigationStack(path: $navigationPath) {
            VStack(spacing: 0) {
                Picker("历史类型", selection: $selectedSegment) {
                    ForEach(Segment.allCases) { seg in
                        Text(seg.rawValue).tag(seg)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                ZStack(alignment: .bottom) {
                    if selectedSegment == .folders {
                        recentFoldersView
                    } else {
                        recentPhotosView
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
            }
            .navigationTitle("历史")
            .toolbar {
                if !store.recentProgresses.isEmpty || !store.historyItems.isEmpty {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("清空", role: .destructive) {
                            showingClearAlert = true
                        }
                    }
                }
            }
            .alert("清空浏览历史？", isPresented: $showingClearAlert) {
                Button("取消", role: .cancel) {}
                Button("清空全部", role: .destructive) {
                    Task { await store.clearHistory() }
                }
            } message: {
                Text("将清空最近浏览记录与文件夹断点位置，不会影响本地收藏和电脑上的文件。")
            }
            .navigationDestination(for: LibraryRoute.self) { route in
                switch route {
                case .shareList(let server):
                    ShareListView(server: server)
                case .folder(let server, let share, let path, let highlight):
                    FolderBrowserView(
                        server: server,
                        share: share,
                        path: path,
                        initialHighlightPath: highlight
                    )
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
        .environment(\.openLibraryRoute) { route in
            navigationPath.append(route)
        }
    }

    @ViewBuilder
    private var recentFoldersView: some View {
        if store.recentProgresses.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "bookmark.slash")
                    .font(.system(size: 46))
                    .foregroundStyle(.secondary)
                Text("暂无目录续看记录")
                    .font(.headline)
                Text("在任意文件夹中全屏看图后，系统会自动记住你看到哪一张，方便下次一键续看。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 36)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemGroupedBackground))
        } else {
            List {
                ForEach(store.recentProgresses) { progress in
                    if let server = store.server(for: progress.serverID) {
                        NavigationLink(
                            value: LibraryRoute.folder(
                                server: server,
                                share: progress.share,
                                path: progress.folderPath,
                                initialHighlightPath: progress.lastItemPath
                            )
                        ) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Image(systemName: "folder.fill")
                                        .foregroundStyle(.tint)
                                    Text(progress.displayFolderName)
                                        .font(.body.weight(.semibold))
                                        .lineLimit(1)
                                    Spacer()
                                    Text("\(progress.lastItemIndex + 1)/\(progress.totalItems)")
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(.tint)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                                }

                                Text("上次看到：\(progress.lastItemName)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)

                                HStack {
                                    Text("\(server.displayName) · /\(progress.share)\(progress.folderPath.isEmpty ? "" : "/\(progress.folderPath)")")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(Formatters.mediumDate.string(from: progress.updatedAt))
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                Task { await store.deleteFolderProgress(progress) }
                            } label: {
                                Label("移除", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
        }
    }

    @ViewBuilder
    private var recentPhotosView: some View {
        let entries = store.historyItems.map(\.entry)
        if entries.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 46))
                    .foregroundStyle(.secondary)
                Text("暂无图片浏览记录")
                    .font(.headline)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemGroupedBackground))
        } else {
            MediaGridCollectionView(
                folders: [],
                folderCovers: [:],
                folderChildCounts: [:],
                mediaItems: entries,
                favoriteIDs: store.favoriteIDs,
                serverResolver: { id in store.server(for: id) },
                columns: $settings.gridColumns,
                scrollToEntryID: $scrollTargetID,
                onSelectFolder: { _ in },
                onSelectMedia: { idx, _ in
                    viewerPresentation = ViewerPresentation(
                        items: entries,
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
