import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

actor AppDatabase {
    static let shared = AppDatabase()

    private var db: OpaquePointer?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport.appendingPathComponent("LanGallery", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbURL = dir.appendingPathComponent("langallery.sqlite")

        var handle: OpaquePointer?
        if sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK {
            db = handle
            exec("PRAGMA journal_mode = WAL;")
            exec("PRAGMA synchronous = NORMAL;")
            createSchema()
        }
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    // MARK: - Schema

    private func createSchema() {
        exec("""
        CREATE TABLE IF NOT EXISTS servers (
            id TEXT PRIMARY KEY,
            json TEXT NOT NULL,
            created_at REAL NOT NULL
        );
        """)

        exec("""
        CREATE TABLE IF NOT EXISTS directory_entries (
            server_id TEXT NOT NULL,
            share TEXT NOT NULL,
            parent_path TEXT NOT NULL,
            path TEXT NOT NULL,
            name TEXT NOT NULL,
            kind TEXT NOT NULL,
            file_size INTEGER NOT NULL,
            modified_at REAL NOT NULL,
            PRIMARY KEY (server_id, share, path)
        );
        """)

        exec("""
        CREATE INDEX IF NOT EXISTS idx_dir_parent
        ON directory_entries (server_id, share, parent_path);
        """)

        exec("""
        CREATE TABLE IF NOT EXISTS folder_progress (
            id TEXT PRIMARY KEY,
            server_id TEXT NOT NULL,
            share TEXT NOT NULL,
            folder_path TEXT NOT NULL,
            last_item_path TEXT NOT NULL,
            last_item_name TEXT NOT NULL,
            last_item_index INTEGER NOT NULL,
            total_items INTEGER NOT NULL,
            updated_at REAL NOT NULL
        );
        """)

        exec("""
        CREATE TABLE IF NOT EXISTS favorites (
            entry_id TEXT PRIMARY KEY,
            entry_json TEXT NOT NULL,
            favorited_at REAL NOT NULL
        );
        """)

        exec("""
        CREATE TABLE IF NOT EXISTS history_items (
            entry_id TEXT PRIMARY KEY,
            entry_json TEXT NOT NULL,
            viewed_at REAL NOT NULL
        );
        """)
    }

    // MARK: - Servers

    func fetchServers() -> [SMBServer] {
        guard let db else { return [] }
        let sql = "SELECT json FROM servers ORDER BY created_at ASC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        var results: [SMBServer] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cStr = sqlite3_column_text(stmt, 0) {
                let json = String(cString: cStr)
                if let data = json.data(using: .utf8),
                   let server = try? decoder.decode(SMBServer.self, from: data) {
                    results.append(server)
                }
            }
        }
        return results
    }

    func fetchServer(id: UUID) -> SMBServer? {
        guard let db else { return nil }
        let sql = "SELECT json FROM servers WHERE id = ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, index: 1, value: id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let cStr = sqlite3_column_text(stmt, 0),
              let data = String(cString: cStr).data(using: .utf8) else {
            return nil
        }
        return try? decoder.decode(SMBServer.self, from: data)
    }

    func saveServer(_ server: SMBServer) {
        guard let db,
              let data = try? encoder.encode(server),
              let json = String(data: data, encoding: .utf8) else { return }

        let sql = """
        INSERT INTO servers (id, json, created_at)
        VALUES (?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET json = excluded.json;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, index: 1, value: server.id.uuidString)
        bindText(stmt, index: 2, value: json)
        sqlite3_bind_double(stmt, 3, server.createdAt.timeIntervalSince1970)
        sqlite3_step(stmt)
    }

    func deleteServer(id: UUID) {
        guard let db else { return }
        let idStr = id.uuidString
        runDelete("DELETE FROM servers WHERE id = ?;", binds: [idStr])
        runDelete("DELETE FROM directory_entries WHERE server_id = ?;", binds: [idStr])
        runDelete("DELETE FROM folder_progress WHERE server_id = ?;", binds: [idStr])
        let prefix = "\(idStr)|%"
        runDelete("DELETE FROM favorites WHERE entry_id LIKE ?;", binds: [prefix])
        runDelete("DELETE FROM history_items WHERE entry_id LIKE ?;", binds: [prefix])
    }

    // MARK: - Directory Cache

    func fetchCachedEntries(serverID: UUID, share: String, parentPath: String) -> [SMBEntry] {
        guard let db else { return [] }
        let cleanParent = SMBPath.normalize(parentPath)
        let sql = """
        SELECT path, name, kind, file_size, modified_at
        FROM directory_entries
        WHERE server_id = ? AND share = ? AND parent_path = ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, index: 1, value: serverID.uuidString)
        bindText(stmt, index: 2, value: share)
        bindText(stmt, index: 3, value: cleanParent)

        var items: [SMBEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let pathC = sqlite3_column_text(stmt, 0),
                  let nameC = sqlite3_column_text(stmt, 1),
                  let kindC = sqlite3_column_text(stmt, 2),
                  let kind = MediaKind(rawValue: String(cString: kindC)) else { continue }
            let path = String(cString: pathC)
            let name = String(cString: nameC)
            let size = sqlite3_column_int64(stmt, 3)
            let modified = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
            items.append(
                SMBEntry(
                    serverID: serverID,
                    share: share,
                    path: path,
                    parentPath: cleanParent,
                    name: name,
                    kind: kind,
                    fileSize: size,
                    modifiedAt: modified
                )
            )
        }
        return items
    }

    func fetchFirstCachedMedia(serverID: UUID, share: String, folderPath: String) -> SMBEntry? {
        guard let db else { return nil }
        let cleanFolder = SMBPath.normalize(folderPath)
        let sql = """
        SELECT path, parent_path, name, kind, file_size, modified_at
        FROM directory_entries
        WHERE server_id = ? AND share = ? AND (parent_path = ? OR parent_path LIKE ?)
          AND kind IN ('image', 'gif')
        ORDER BY parent_path ASC, name ASC
        LIMIT 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }

        let subPattern = cleanFolder.isEmpty ? "%" : "\(cleanFolder)/%"
        bindText(stmt, index: 1, value: serverID.uuidString)
        bindText(stmt, index: 2, value: share)
        bindText(stmt, index: 3, value: cleanFolder)
        bindText(stmt, index: 4, value: subPattern)

        guard sqlite3_step(stmt) == SQLITE_ROW,
              let pathC = sqlite3_column_text(stmt, 0),
              let parentC = sqlite3_column_text(stmt, 1),
              let nameC = sqlite3_column_text(stmt, 2),
              let kindC = sqlite3_column_text(stmt, 3),
              let kind = MediaKind(rawValue: String(cString: kindC)) else {
            return nil
        }

        return SMBEntry(
            serverID: serverID,
            share: share,
            path: String(cString: pathC),
            parentPath: String(cString: parentC),
            name: String(cString: nameC),
            kind: kind,
            fileSize: sqlite3_column_int64(stmt, 4),
            modifiedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))
        )
    }

    func cachedChildCount(serverID: UUID, share: String, folderPath: String) -> Int? {
        guard let db else { return nil }
        let cleanFolder = SMBPath.normalize(folderPath)
        let sql = """
        SELECT COUNT(*) FROM directory_entries
        WHERE server_id = ? AND share = ? AND parent_path = ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, index: 1, value: serverID.uuidString)
        bindText(stmt, index: 2, value: share)
        bindText(stmt, index: 3, value: cleanFolder)

        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let count = Int(sqlite3_column_int64(stmt, 0))
        return count > 0 ? count : nil
    }

    func replaceCachedEntries(_ entries: [SMBEntry], serverID: UUID, share: String, parentPath: String) {
        guard let db else { return }
        let cleanParent = SMBPath.normalize(parentPath)
        exec("BEGIN IMMEDIATE TRANSACTION;")

        runDelete(
            "DELETE FROM directory_entries WHERE server_id = ? AND share = ? AND parent_path = ?;",
            binds: [serverID.uuidString, share, cleanParent]
        )

        let insertSQL = """
        INSERT OR REPLACE INTO directory_entries
        (server_id, share, parent_path, path, name, kind, file_size, modified_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil) == SQLITE_OK {
            for entry in entries {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                bindText(stmt, index: 1, value: entry.serverID.uuidString)
                bindText(stmt, index: 2, value: entry.share)
                bindText(stmt, index: 3, value: entry.parentPath)
                bindText(stmt, index: 4, value: entry.path)
                bindText(stmt, index: 5, value: entry.name)
                bindText(stmt, index: 6, value: entry.kind.rawValue)
                sqlite3_bind_int64(stmt, 7, entry.fileSize)
                sqlite3_bind_double(stmt, 8, entry.modifiedAt.timeIntervalSince1970)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
        exec("COMMIT;")
    }

    func clearDirectoryCache() {
        exec("DELETE FROM directory_entries;")
    }

    // MARK: - Folder Progress (Resume Reading)

    func saveFolderProgress(_ progress: FolderProgress) {
        guard let db else { return }
        let sql = """
        INSERT OR REPLACE INTO folder_progress
        (id, server_id, share, folder_path, last_item_path, last_item_name, last_item_index, total_items, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, index: 1, value: progress.id)
        bindText(stmt, index: 2, value: progress.serverID.uuidString)
        bindText(stmt, index: 3, value: progress.share)
        bindText(stmt, index: 4, value: SMBPath.normalize(progress.folderPath))
        bindText(stmt, index: 5, value: SMBPath.normalize(progress.lastItemPath))
        bindText(stmt, index: 6, value: progress.lastItemName)
        sqlite3_bind_int64(stmt, 7, Int64(progress.lastItemIndex))
        sqlite3_bind_int64(stmt, 8, Int64(progress.totalItems))
        sqlite3_bind_double(stmt, 9, progress.updatedAt.timeIntervalSince1970)
        sqlite3_step(stmt)
    }

    func fetchFolderProgress(serverID: UUID, share: String, folderPath: String) -> FolderProgress? {
        guard let db else { return nil }
        let clean = SMBPath.normalize(folderPath)
        let id = "\(serverID.uuidString)|\(share)|\(clean)"
        let sql = """
        SELECT server_id, share, folder_path, last_item_path, last_item_name, last_item_index, total_items, updated_at
        FROM folder_progress WHERE id = ? LIMIT 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, index: 1, value: id)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return readProgressRow(stmt)
    }

    func fetchRecentFolderProgress(limit: Int = 40) -> [FolderProgress] {
        guard let db else { return [] }
        let sql = """
        SELECT server_id, share, folder_path, last_item_path, last_item_name, last_item_index, total_items, updated_at
        FROM folder_progress
        ORDER BY updated_at DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int64(stmt, 1, Int64(limit))
        var results: [FolderProgress] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let item = readProgressRow(stmt) {
                results.append(item)
            }
        }
        return results
    }

    func deleteFolderProgress(id: String) {
        runDelete("DELETE FROM folder_progress WHERE id = ?;", binds: [id])
    }

    private func readProgressRow(_ stmt: OpaquePointer?) -> FolderProgress? {
        guard let sID = sqlite3_column_text(stmt, 0),
              let uuid = UUID(uuidString: String(cString: sID)),
              let shareC = sqlite3_column_text(stmt, 1),
              let folderC = sqlite3_column_text(stmt, 2),
              let itemPathC = sqlite3_column_text(stmt, 3),
              let itemNameC = sqlite3_column_text(stmt, 4) else {
            return nil
        }
        return FolderProgress(
            serverID: uuid,
            share: String(cString: shareC),
            folderPath: String(cString: folderC),
            lastItemPath: String(cString: itemPathC),
            lastItemName: String(cString: itemNameC),
            lastItemIndex: Int(sqlite3_column_int64(stmt, 5)),
            totalItems: Int(sqlite3_column_int64(stmt, 6)),
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7))
        )
    }

    // MARK: - Favorites

    func fetchFavorites() -> [FavoriteRecord] {
        guard let db else { return [] }
        let sql = "SELECT entry_json, favorited_at FROM favorites ORDER BY favorited_at DESC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        var records: [FavoriteRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let jsonC = sqlite3_column_text(stmt, 0),
                  let data = String(cString: jsonC).data(using: .utf8),
                  let entry = try? decoder.decode(SMBEntry.self, from: data) else { continue }
            let date = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
            records.append(FavoriteRecord(entry: entry, favoritedAt: date))
        }
        return records
    }

    func fetchFavoriteIDs() -> Set<String> {
        guard let db else { return [] }
        let sql = "SELECT entry_id FROM favorites;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        var ids = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cStr = sqlite3_column_text(stmt, 0) {
                ids.insert(String(cString: cStr))
            }
        }
        return ids
    }

    func setFavorite(_ entry: SMBEntry, isFavorite: Bool) {
        guard let db else { return }
        if !isFavorite {
            runDelete("DELETE FROM favorites WHERE entry_id = ?;", binds: [entry.id])
            return
        }
        guard let data = try? encoder.encode(entry),
              let json = String(data: data, encoding: .utf8) else { return }

        let sql = """
        INSERT OR REPLACE INTO favorites (entry_id, entry_json, favorited_at)
        VALUES (?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, index: 1, value: entry.id)
        bindText(stmt, index: 2, value: json)
        sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
        sqlite3_step(stmt)
    }

    // MARK: - History

    func recordHistory(entry: SMBEntry) {
        guard let db,
              let data = try? encoder.encode(entry),
              let json = String(data: data, encoding: .utf8) else { return }

        let sql = """
        INSERT OR REPLACE INTO history_items (entry_id, entry_json, viewed_at)
        VALUES (?, ?, ?);
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            bindText(stmt, index: 1, value: entry.id)
            bindText(stmt, index: 2, value: json)
            sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }

        // Keep history table bounded to most recent 500 items
        exec("""
        DELETE FROM history_items WHERE entry_id NOT IN (
            SELECT entry_id FROM history_items ORDER BY viewed_at DESC LIMIT 500
        );
        """)
    }

    func fetchHistory(limit: Int = 200) -> [HistoryRecord] {
        guard let db else { return [] }
        let sql = "SELECT entry_json, viewed_at FROM history_items ORDER BY viewed_at DESC LIMIT ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int64(stmt, 1, Int64(limit))
        var records: [HistoryRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let jsonC = sqlite3_column_text(stmt, 0),
                  let data = String(cString: jsonC).data(using: .utf8),
                  let entry = try? decoder.decode(SMBEntry.self, from: data) else { continue }
            let date = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
            records.append(HistoryRecord(entry: entry, viewedAt: date))
        }
        return records
    }

    func deleteHistoryItem(entryID: String) {
        runDelete("DELETE FROM history_items WHERE entry_id = ?;", binds: [entryID])
    }

    func clearHistory() {
        exec("DELETE FROM history_items;")
        exec("DELETE FROM folder_progress;")
    }

    // MARK: - SQLite Helpers

    private func exec(_ sql: String) {
        guard let db else { return }
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func runDelete(_ sql: String, binds: [String]) {
        guard let db else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        for (idx, value) in binds.enumerated() {
            bindText(stmt, index: Int32(idx + 1), value: value)
        }
        sqlite3_step(stmt)
    }

    private func bindText(_ stmt: OpaquePointer?, index: Int32, value: String) {
        sqlite3_bind_text(stmt, index, (value as NSString).utf8String, -1, sqliteTransient)
    }
}
