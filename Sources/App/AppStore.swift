import Foundation

@MainActor
final class AppStore: ObservableObject {
    static let shared = AppStore()

    @Published private(set) var servers: [SMBServer] = []
    @Published private(set) var favoriteIDs: Set<String> = []
    @Published private(set) var favorites: [FavoriteRecord] = []
    @Published private(set) var hasLoaded = false

    private let db = AppDatabase.shared

    private init() {}

    var favoriteFolders: [SMBEntry] {
        favorites.map(\.entry).filter(\.isFolder)
    }

    var favoriteMedia: [SMBEntry] {
        favorites.map(\.entry).filter(\.isMedia)
    }

    func loadInitialData() async {
        async let loadedServers = db.fetchServers()
        async let loadedFavIDs = db.fetchFavoriteIDs()
        async let loadedFavorites = db.fetchFavorites()

        servers = await loadedServers
        favoriteIDs = await loadedFavIDs
        favorites = await loadedFavorites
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
    }

    // MARK: - Favorites (Folders & Media)

    func isFavorite(_ entry: SMBEntry) -> Bool {
        favoriteIDs.contains(entry.id)
    }

    func isFavorite(id: String) -> Bool {
        favoriteIDs.contains(id)
    }

    @discardableResult
    func toggleFavorite(_ entry: SMBEntry) -> Bool {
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
        return nextState
    }
}
