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

    /// Keyed by `folder.id` for collision-free cover & count lookup.
    @Published private(set) var folderCovers: [String: SMBEntry] = [:]
    @Published private(set) var folderChildCounts: [String: Int] = [:]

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
    private var coverTask: Task<Void, Never>?

    init(server: SMBServer, share: String, path: String) {
        self.server = server
        self.share = share
        self.path = SMBPath.normalize(path)
        self.sortOption = AppSettings.shared.defaultSortOption
    }

    deinit {
        syncTask?.cancel()
        coverTask?.cancel()
    }

    var displayTitle: String {
        SMBPath.displayTitle(share: share, path: path)
    }

    var currentFolderEntry: SMBEntry {
        SMBEntry(
            serverID: server.id,
            share: share,
            path: path,
            parentPath: SMBPath.parent(of: path),
            name: displayTitle,
            kind: .folder,
            fileSize: 0,
            modifiedAt: Date()
        )
    }

    func cancelBackgroundCoverLoading() {
        coverTask?.cancel()
        coverTask = nil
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
        // 1. Instant SQLite cache render + immediately prioritize cached folder covers
        if !includeSubfolders {
            let cached = await AppDatabase.shared.fetchCachedEntries(
                serverID: server.id,
                share: share,
                parentPath: path
            )
            if !cached.isEmpty {
                rawEntries = cached
                hasLoadedOnce = true
                await prioritizeFolderCovers(for: filteredFolders, allowRemoteDiscovery: false)
            }
        }

        // 2. Live SMB sync
        await syncFromSMB()
    }

    func toggleIncludeSubfolders(_ newValue: Bool) {
        guard includeSubfolders != newValue else { return }
        includeSubfolders = newValue
        cancelBackgroundCoverLoading()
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
                await prioritizeFolderCovers(for: filteredFolders, allowRemoteDiscovery: true)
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

    /// Loads cached folder covers immediately and discovers/pre-warms uncached folder covers
    /// concurrently at `.high` priority ahead of regular grid thumbnails.
    private func prioritizeFolderCovers(for folders: [SMBEntry], allowRemoteDiscovery: Bool) async {
        guard !folders.isEmpty else { return }

        var uncachedFolders: [SMBEntry] = []
        var coversToPrewarm: [SMBEntry] = []

        for folder in folders {
            if let cachedCover = await AppDatabase.shared.fetchFirstCachedMedia(
                serverID: server.id,
                share: share,
                folderPath: folder.path
            ) {
                folderCovers[folder.id] = cachedCover
                if MediaPipeline.shared.cachedMemoryThumbnail(for: cachedCover) == nil {
                    coversToPrewarm.append(cachedCover)
                }
            } else {
                uncachedFolders.append(folder)
            }

            if let count = await AppDatabase.shared.cachedChildCount(
                serverID: server.id,
                share: share,
                folderPath: folder.path
            ) {
                folderChildCounts[folder.id] = count
            }
        }

        guard allowRemoteDiscovery || !coversToPrewarm.isEmpty else { return }

        cancelBackgroundCoverLoading()
        let targetServer = server
        let targetShare = share
        let prewarmList = coversToPrewarm
        let pendingFolders = uncachedFolders

        coverTask = Task { [weak self] in
            // 1. Pre-warm already-known folder cover thumbnails first at `.high` priority
            await withTaskGroup(of: Void.self) { group in
                let maxConcurrent = 3
                var index = 0
                for _ in 0..<min(maxConcurrent, prewarmList.count) {
                    let cover = prewarmList[index]
                    index += 1
                    group.addTask {
                        _ = try? await MediaPipeline.shared.thumbnail(
                            for: cover,
                            server: targetServer,
                            priority: .high
                        )
                    }
                }
                while await group.next() != nil {
                    if Task.isCancelled { break }
                    if index < prewarmList.count {
                        let cover = prewarmList[index]
                        index += 1
                        group.addTask {
                            _ = try? await MediaPipeline.shared.thumbnail(
                                for: cover,
                                server: targetServer,
                                priority: .high
                            )
                        }
                    }
                }
            }

            guard allowRemoteDiscovery, !pendingFolders.isEmpty, !Task.isCancelled else { return }

            // 2. Concurrently discover uncached folder covers (up to 3 parallel data-slot workers)
            await withTaskGroup(of: (String, SMBEntry?, Int)?.self) { group in
                let maxConcurrent = 3
                var nextIdx = 0

                func enqueueNext() {
                    guard nextIdx < pendingFolders.count, !Task.isCancelled else { return }
                    let folder = pendingFolders[nextIdx]
                    nextIdx += 1
                    group.addTask {
                        if Task.isCancelled { return nil }
                        guard let result = try? await SMBService.shared.discoverFolderCover(
                            server: targetServer,
                            share: targetShare,
                            folderPath: folder.path
                        ) else { return nil }
                        if Task.isCancelled { return nil }

                        await AppDatabase.shared.replaceCachedEntries(
                            result.directChildren,
                            serverID: targetServer.id,
                            share: targetShare,
                            parentPath: folder.path
                        )

                        // Decode cover thumbnail at `.high` priority before/as card renders
                        if let cover = result.cover {
                            _ = try? await MediaPipeline.shared.thumbnail(
                                for: cover,
                                server: targetServer,
                                priority: .high
                            )
                        }
                        if Task.isCancelled { return nil }
                        return (folder.id, result.cover, result.directChildren.count)
                    }
                }

                for _ in 0..<min(maxConcurrent, pendingFolders.count) {
                    enqueueNext()
                }
                while let outcome = await group.next() {
                    if Task.isCancelled { break }
                    if let self, let (folderID, cover, count) = outcome {
                        self.folderChildCounts[folderID] = count
                        if let cover {
                            self.folderCovers[folderID] = cover
                        }
                    }
                    enqueueNext()
                }
            }
        }
    }
}
