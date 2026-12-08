import Foundation

@MainActor
final class AppStore: ObservableObject {
    static let shared = AppStore()

    @Published private(set) var servers: [SMBServer] = []
    @Published private(set) var favoriteIDs: Set<String> = []
    @Published private(set) var favorites: [FavoriteRecord] = []
    @Published private(set) var recentProgresses: [FolderProgress] = []
    @Published private(set) var historyItems: [HistoryRecord] = []
    @Published private(set) var hasLoaded = false

    private let db = AppDatabase.shared

    private init() {}

    func loadInitialData() async {
        async let loadedServers = db.fetchServers()
        async let loadedFavIDs = db.fetchFavoriteIDs()
        async let loadedFavorites = db.fetchFavorites()
        async let loadedProgress = db.fetchRecentFolderProgress(limit: 40)
        async let loadedHistory = db.fetchHistory(limit: 200)

        servers = await loadedServers
        favoriteIDs = await loadedFavIDs
        favorites = await loadedFavorites
        recentProgresses = await loadedProgress
        historyItems = await loadedHistory
        hasLoaded = true
    }

    func server(for id: UUID) -> SMBServer? {
        servers.first(where: { $0.id == id })
    }

    func saveServer(_ server: SMBServer, password: String) async {
        if server.isGuest {
            KeychainStore.deletePassword(for: server.id)
        } else {
            KeychainStore.savePassword(password, for: server.id)
        }
        await db.saveServer(server)
        await SMBService.shared.invalidateServer(server.id)
        servers = await db.fetchServers()
    }

    func deleteServer(_ server: SMBServer) async {
        KeychainStore.deletePassword(for: server.id)
        await SMBService.shared.invalidateServer(server.id)
        await db.deleteServer(id: server.id)
        servers = await db.fetchServers()
        favoriteIDs = await db.fetchFavoriteIDs()
        favorites = await db.fetchFavorites()
        recentProgresses = await db.fetchRecentFolderProgress(limit: 40)
        historyItems = await db.fetchHistory(limit: 200)
    }

    // MARK: - Favorites

    func isFavorite(_ entry: SMBEntry) -> Bool {
        favoriteIDs.contains(entry.id)
    }

    func toggleFavorite(_ entry: SMBEntry) {
        let nextState = !favoriteIDs.contains(entry.id)
        if nextState {
            favoriteIDs.insert(entry.id)
        } else {
            favoriteIDs.remove(entry.id)
        }
        Task {
            await db.setFavorite(entry, isFavorite: nextState)
            favorites = await db.fetchFavorites()
        }
    }

    // MARK: - History & Resume Progress

    func recordViewed(
        entry: SMBEntry,
        folderPath: String? = nil,
        itemIndex: Int? = nil,
        totalItems: Int? = nil
    ) {
        Task {
            await db.recordHistory(entry: entry)
            if let folderPath, let itemIndex, let totalItems, totalItems > 0 {
                let progress = FolderProgress(
                    serverID: entry.serverID,
                    share: entry.share,
                    folderPath: SMBPath.normalize(folderPath),
                    lastItemPath: entry.path,
                    lastItemName: entry.name,
                    lastItemIndex: itemIndex,
                    totalItems: totalItems,
                    updatedAt: Date()
                )
                await db.saveFolderProgress(progress)
                recentProgresses = await db.fetchRecentFolderProgress(limit: 40)
            }
            historyItems = await db.fetchHistory(limit: 200)
        }
    }

    func fetchFolderProgress(serverID: UUID, share: String, folderPath: String) async -> FolderProgress? {
        await db.fetchFolderProgress(serverID: serverID, share: share, folderPath: folderPath)
    }

    func deleteFolderProgress(_ progress: FolderProgress) async {
        await db.deleteFolderProgress(id: progress.id)
        recentProgresses = await db.fetchRecentFolderProgress(limit: 40)
    }

    func deleteHistoryItem(_ record: HistoryRecord) async {
        await db.deleteHistoryItem(entryID: record.entry.id)
        historyItems = await db.fetchHistory(limit: 200)
    }

    func clearHistory() async {
        await db.clearHistory()
        recentProgresses = []
        historyItems = []
    }
}
