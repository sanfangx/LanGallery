import Foundation

@MainActor
final class FolderBrowserViewModel: ObservableObject {
    let server: SMBServer
    let share: String
    let path: String

    @Published private(set) var rawEntries: [SMBEntry] = []
    @Published private(set) var folderCovers: [String: SMBEntry] = [:]
    @Published private(set) var folderChildCounts: [String: Int] = [:]
    @Published private(set) var savedProgress: FolderProgress?
    @Published var isResumeBannerDismissed = false

    @Published var sortOption: SortOption
    @Published var mediaFilter: MediaFilter = .all
    @Published var searchText: String = ""
    @Published var includeSubfolders: Bool = false

    @Published private(set) var isSyncing = false
    @Published private(set) var hasLoadedOnce = false
    @Published private(set) var errorMessage: String?

    private var syncTask: Task<Void, Never>?
    private var coverTasks: [String: Task<Void, Never>] = [:]

    init(server: SMBServer, share: String, path: String) {
        self.server = server
        self.share = share
        self.path = SMBPath.normalize(path)
        self.sortOption = AppSettings.shared.defaultSortOption
    }

    deinit {
        syncTask?.cancel()
        for task in coverTasks.values {
            task.cancel()
        }
    }

    var displayTitle: String {
        SMBPath.displayTitle(share: share, path: path)
    }

    var filteredFolders: [SMBEntry] {
        guard !includeSubfolders else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = rawEntries.filter { entry in
            guard entry.isFolder else { return false }
            if query.isEmpty { return true }
            return entry.name.lowercased().contains(query)
        }
        return base.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var filteredMedia: [SMBEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = rawEntries.filter { entry in
            guard mediaFilter.matches(entry) else { return false }
            if query.isEmpty { return true }
            return entry.name.lowercased().contains(query)
        }
        return sortOption.sort(base)
    }

    var totalMediaCount: Int {
        rawEntries.reduce(0) { $0 + ($1.isMedia ? 1 : 0) }
    }

    var totalGIFCount: Int {
        rawEntries.reduce(0) { $0 + ($1.isGIF ? 1 : 0) }
    }

    func loadInitial() async {
        // 1. Instant SQLite cache render
        if !includeSubfolders {
            let cached = await AppDatabase.shared.fetchCachedEntries(
                serverID: server.id,
                share: share,
                parentPath: path
            )
            if !cached.isEmpty {
                rawEntries = cached
                hasLoadedOnce = true
                await refreshCachedFolderMetadata(for: cached.filter(\.isFolder))
            }
        }

        // 2. Load saved resume-reading progress
        savedProgress = await AppDatabase.shared.fetchFolderProgress(
            serverID: server.id,
            share: share,
            folderPath: path
        )

        // 3. Live SMB sync
        await syncFromSMB()
    }

    func toggleIncludeSubfolders(_ newValue: Bool) {
        guard includeSubfolders != newValue else { return }
        includeSubfolders = newValue
        syncTask?.cancel()
        syncTask = Task {
            await syncFromSMB()
        }
    }

    func syncFromSMB() async {
        isSyncing = true
        errorMessage = nil
        defer {
            isSyncing = false
            hasLoadedOnce = true
        }

        do {
            let liveEntries = try await SMBService.shared.listDirectory(
                server: server,
                share: share,
                path: path,
                recursive: includeSubfolders
            )
            try Task.checkCancellation()
            rawEntries = liveEntries

            if !includeSubfolders {
                await AppDatabase.shared.replaceCachedEntries(
                    liveEntries,
                    serverID: server.id,
                    share: share,
                    parentPath: path
                )
                let subFolders = liveEntries.filter(\.isFolder)
                await refreshCachedFolderMetadata(for: subFolders)
            }
        } catch is CancellationError {
            return
        } catch {
            if rawEntries.isEmpty {
                errorMessage = error.localizedDescription
            } else {
                errorMessage = "刷新失败（当前显示本地缓存）：\(error.localizedDescription)"
            }
        }
    }

    func refreshSavedProgress() async {
        savedProgress = await AppDatabase.shared.fetchFolderProgress(
            serverID: server.id,
            share: share,
            folderPath: path
        )
    }

    /// Resolves cached cover image & child count for visible subfolder cards, falling back to a lightweight SMB peek.
    private func refreshCachedFolderMetadata(for folders: [SMBEntry]) async {
        for folder in folders {
            if let cover = await AppDatabase.shared.fetchFirstCachedMedia(
                serverID: server.id,
                share: share,
                folderPath: folder.path
            ) {
                folderCovers[folder.path] = cover
            }
            if let count = await AppDatabase.shared.cachedChildCount(
                serverID: server.id,
                share: share,
                folderPath: folder.path
            ) {
                folderChildCounts[folder.path] = count
            }
        }

        // Gently peek first few uncached subfolders at low priority so folder cards look alive
        let uncached = folders.filter { folderCovers[$0.path] == nil }.prefix(8)
        for folder in uncached {
            guard coverTasks[folder.path] == nil else { continue }
            coverTasks[folder.path] = Task.detached(priority: .utility) { [weak self, server, share] in
                guard let self else { return }
                guard let children = try? await SMBService.shared.listDirectory(
                    server: server,
                    share: share,
                    path: folder.path,
                    recursive: false
                ) else { return }
                await AppDatabase.shared.replaceCachedEntries(
                    children,
                    serverID: server.id,
                    share: share,
                    parentPath: folder.path
                )
                let firstMedia = children
                    .filter(\.isMedia)
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                    .first
                let totalCount = children.count
                await MainActor.run {
                    self.folderChildCounts[folder.path] = totalCount
                    if let firstMedia {
                        self.folderCovers[folder.path] = firstMedia
                    }
                    self.coverTasks.removeValue(forKey: folder.path)
                }
            }
        }
    }
}
