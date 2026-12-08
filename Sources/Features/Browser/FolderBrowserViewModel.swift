import Foundation

@MainActor
final class FolderBrowserViewModel: ObservableObject {
    let server: SMBServer
    let share: String
    let path: String

    @Published private(set) var rawEntries: [SMBEntry] = [] {
        didSet { recomputeFilteredLists() }
    }
    @Published private(set) var filteredFolders: [SMBEntry] = []
    @Published private(set) var filteredMedia: [SMBEntry] = []
    @Published private(set) var filteredGIFCount: Int = 0

    @Published private(set) var folderCovers: [String: SMBEntry] = [:]
    @Published private(set) var folderChildCounts: [String: Int] = [:]
    @Published private(set) var savedProgress: FolderProgress?
    @Published var isResumeBannerDismissed = false

    @Published var sortOption: SortOption {
        didSet { recomputeFilteredLists() }
    }
    @Published var mediaFilter: MediaFilter = .all {
        didSet { recomputeFilteredLists() }
    }
    @Published var searchText: String = "" {
        didSet { recomputeFilteredLists() }
    }
    @Published var includeSubfolders: Bool = false {
        didSet { recomputeFilteredLists() }
    }

    @Published private(set) var isSyncing = false
    @Published private(set) var hasLoadedOnce = false
    @Published private(set) var errorMessage: String?

    private var syncTask: Task<Void, Never>?
    private var coverPeekTask: Task<Void, Never>?

    init(server: SMBServer, share: String, path: String) {
        self.server = server
        self.share = share
        self.path = SMBPath.normalize(path)
        self.sortOption = AppSettings.shared.defaultSortOption
    }

    deinit {
        syncTask?.cancel()
        coverPeekTask?.cancel()
    }

    var displayTitle: String {
        SMBPath.displayTitle(share: share, path: path)
    }

    func cancelBackgroundCoverPeeks() {
        coverPeekTask?.cancel()
        coverPeekTask = nil
    }

    private func recomputeFilteredLists() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if includeSubfolders {
            filteredFolders = []
        } else {
            let folders = rawEntries.filter { entry in
                guard entry.isFolder else { return false }
                if query.isEmpty { return true }
                return entry.name.lowercased().contains(query)
            }
            filteredFolders = folders.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }

        let media = rawEntries.filter { entry in
            guard mediaFilter.matches(entry) else { return false }
            if query.isEmpty { return true }
            return entry.name.lowercased().contains(query)
        }
        let sortedMedia = sortOption.sort(media)
        filteredMedia = sortedMedia
        filteredGIFCount = sortedMedia.reduce(0) { $0 + ($1.isGIF ? 1 : 0) }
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
                await loadCachedFolderMetadata(for: cached.filter(\.isFolder))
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
        cancelBackgroundCoverPeeks()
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
                recursive: includeSubfolders,
                priority: .high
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
                await loadCachedFolderMetadata(for: subFolders)
                scheduleSequentialCoverPeeks(for: subFolders)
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

    private func loadCachedFolderMetadata(for folders: [SMBEntry]) async {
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
    }

    /// Sequentially peeks up to 6 uncached subfolders at `.low` priority so active navigation is never blocked.
    private func scheduleSequentialCoverPeeks(for folders: [SMBEntry]) {
        cancelBackgroundCoverPeeks()
        let uncached = Array(folders.filter { folderCovers[$0.path] == nil }.prefix(6))
        guard !uncached.isEmpty else { return }

        let targetServer = server
        let targetShare = share

        coverPeekTask = Task.detached(priority: .utility) { [weak self] in
            for folder in uncached {
                if Task.isCancelled { return }
                guard let children = try? await SMBService.shared.listDirectory(
                    server: targetServer,
                    share: targetShare,
                    path: folder.path,
                    recursive: false,
                    priority: .low
                ) else {
                    if Task.isCancelled { return }
                    continue
                }
                if Task.isCancelled { return }

                await AppDatabase.shared.replaceCachedEntries(
                    children,
                    serverID: targetServer.id,
                    share: targetShare,
                    parentPath: folder.path
                )

                let firstMedia = children
                    .filter(\.isMedia)
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                    .first
                let totalCount = children.count

                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.folderChildCounts[folder.path] = totalCount
                    if let firstMedia {
                        self.folderCovers[folder.path] = firstMedia
                    }
                }
            }
        }
    }
}
