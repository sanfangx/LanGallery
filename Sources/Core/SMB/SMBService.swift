import AMSMB2
import Foundation
import os

enum SMBServiceError: LocalizedError {
    case invalidServerURL
    case serverNotFound
    case emptyShareName
    case aborted

    var errorDescription: String? {
        switch self {
        case .invalidServerURL: return "SMB 服务器地址格式无效。"
        case .serverNotFound: return "未找到对应的 SMB 服务器配置。"
        case .emptyShareName: return "未指定共享文件夹名称。"
        case .aborted: return "传输已取消。"
        }
    }
}

enum SMBTaskPriority: Int, Comparable {
    case low = 0
    case normal = 1
    case high = 2

    static func < (lhs: SMBTaskPriority, rhs: SMBTaskPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

// MARK: - Single Dedicated SMB Slot

private final class SMBSlot: @unchecked Sendable {
    let server: SMBServer
    let share: String
    let password: String

    private var manager: SMB2Manager?
    private var isConnected = false

    init(server: SMBServer, share: String, password: String) {
        self.server = server
        self.share = share
        self.password = password
    }

    func makeManager() throws -> SMB2Manager {
        guard let url = server.smbURL else {
            throw SMBServiceError.invalidServerURL
        }
        let credential: URLCredential?
        if server.isGuest {
            credential = URLCredential(user: "guest", password: "", persistence: .forSession)
        } else {
            credential = URLCredential(user: server.username, password: password, persistence: .forSession)
        }
        guard let mgr = SMB2Manager(url: url, domain: server.domain, credential: credential) else {
            throw SMBServiceError.invalidServerURL
        }
        mgr.timeout = 25.0
        return mgr
    }

    func ensureConnected() async throws -> SMB2Manager {
        if let manager, isConnected {
            return manager
        }
        let fresh = try makeManager()
        try await fresh.connectShare(name: share)
        self.manager = fresh
        self.isConnected = true
        return fresh
    }

    func reset() {
        let old = manager
        manager = nil
        isConnected = false
        if let old {
            old.disconnectShare(gracefully: false, completionHandler: nil)
        }
    }

    func performWithRetry<T>(_ body: (SMB2Manager) async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let firstMgr = try await ensureConnected()
        do {
            return try await body(firstMgr)
        } catch {
            if error is CancellationError || Task.isCancelled {
                throw CancellationError()
            }
            // Retry once on a fresh connection to handle silent TCP drops after app backgrounding
            reset()
            try Task.checkCancellation()
            let retryMgr = try await ensureConnected()
            return try await body(retryMgr)
        }
    }
}

// MARK: - Priority Slot Pool per (Server, Share)

private actor ShareConnectionPool {
    private let server: SMBServer
    private let share: String
    private let password: String
    private var maxDataSlots: Int

    private let controlSlot: SMBSlot
    private var controlInUse = false
    private var controlWaiters: [Waiter] = []

    private var allDataSlots: [SMBSlot] = []
    private var idleDataSlots: [SMBSlot] = []
    private var dataWaiters: [Waiter] = []

    private struct Waiter {
        let id: UUID
        let priority: SMBTaskPriority
        let continuation: CheckedContinuation<SMBSlot, Error>
    }

    init(server: SMBServer, share: String, password: String, maxDataSlots: Int) {
        self.server = server
        self.share = share
        self.password = password
        self.maxDataSlots = max(2, min(maxDataSlots, 6))
        self.controlSlot = SMBSlot(server: server, share: share, password: password)
    }

    func updateMaxDataSlots(_ newMax: Int) {
        maxDataSlots = max(2, min(newMax, 6))
    }

    func disconnectAll() {
        controlSlot.reset()
        for slot in allDataSlots {
            slot.reset()
        }
        allDataSlots.removeAll()
        idleDataSlots.removeAll()
    }

    func withControlSlot<T>(
        priority: SMBTaskPriority = .high,
        _ operation: (SMBSlot) async throws -> T
    ) async throws -> T {
        let slot = try await acquireControlSlot(priority: priority)
        defer { releaseControlSlot() }
        return try await operation(slot)
    }

    func withDataSlot<T>(
        priority: SMBTaskPriority,
        _ operation: (SMBSlot) async throws -> T
    ) async throws -> T {
        let slot = try await acquireDataSlot(priority: priority)
        defer { releaseDataSlot(slot) }
        return try await operation(slot)
    }

    private func acquireControlSlot(priority: SMBTaskPriority) async throws -> SMBSlot {
        try Task.checkCancellation()
        if !controlInUse {
            controlInUse = true
            return controlSlot
        }
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let waiter = Waiter(id: waiterID, priority: priority, continuation: continuation)
                if let idx = controlWaiters.firstIndex(where: { $0.priority < priority }) {
                    controlWaiters.insert(waiter, at: idx)
                } else {
                    controlWaiters.append(waiter)
                }
            }
        } onCancel: {
            Task {
                await self.cancelControlWaiter(id: waiterID)
            }
        }
    }

    private func cancelControlWaiter(id: UUID) {
        if let idx = controlWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = controlWaiters.remove(at: idx)
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    private func releaseControlSlot() {
        if !controlWaiters.isEmpty {
            let next = controlWaiters.removeFirst()
            next.continuation.resume(returning: controlSlot)
        } else {
            controlInUse = false
        }
    }

    private func acquireDataSlot(priority: SMBTaskPriority) async throws -> SMBSlot {
        try Task.checkCancellation()

        if let slot = idleDataSlots.popLast() {
            return slot
        }

        if allDataSlots.count < maxDataSlots {
            let slot = SMBSlot(server: server, share: share, password: password)
            allDataSlots.append(slot)
            return slot
        }

        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let waiter = Waiter(id: waiterID, priority: priority, continuation: continuation)
                // Insert keeping highest priority first; FIFO within same priority
                if let idx = dataWaiters.firstIndex(where: { $0.priority < priority }) {
                    dataWaiters.insert(waiter, at: idx)
                } else {
                    dataWaiters.append(waiter)
                }
            }
        } onCancel: {
            Task {
                await self.cancelDataWaiter(id: waiterID)
            }
        }
    }

    private func cancelDataWaiter(id: UUID) {
        if let idx = dataWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = dataWaiters.remove(at: idx)
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    private func releaseDataSlot(_ slot: SMBSlot) {
        if !dataWaiters.isEmpty {
            let next = dataWaiters.removeFirst()
            next.continuation.resume(returning: slot)
        } else {
            idleDataSlots.append(slot)
        }
    }
}

// MARK: - Top-Level SMB Service

actor SMBService {
    static let shared = SMBService()

    private struct PoolKey: Hashable {
        let serverID: UUID
        let share: String
    }

    private var pools: [PoolKey: ShareConnectionPool] = [:]
    private var maxConnectionsPerShare: Int = 4

    func updateMaxConnections(_ count: Int) async {
        maxConnectionsPerShare = max(2, min(count, 6))
        for pool in pools.values {
            await pool.updateMaxDataSlots(maxConnectionsPerShare)
        }
    }

    func invalidateServer(_ serverID: UUID) async {
        let keys = pools.keys.filter { $0.serverID == serverID }
        for key in keys {
            if let pool = pools.removeValue(forKey: key) {
                await pool.disconnectAll()
            }
        }
    }

    func disconnectAll() async {
        for pool in pools.values {
            await pool.disconnectAll()
        }
        pools.removeAll()
    }

    // MARK: - Share Discovery & Connection Test

    func listShares(server: SMBServer, passwordOverride: String? = nil) async throws -> [SMBShareInfo] {
        guard let url = server.smbURL else {
            throw SMBServiceError.invalidServerURL
        }
        let password = passwordOverride ?? KeychainStore.loadPassword(for: server.id)
        let credential: URLCredential?
        if server.isGuest {
            credential = URLCredential(user: "guest", password: "", persistence: .forSession)
        } else {
            credential = URLCredential(user: server.username, password: password, persistence: .forSession)
        }
        guard let manager = SMB2Manager(url: url, domain: server.domain, credential: credential) else {
            throw SMBServiceError.invalidServerURL
        }
        manager.timeout = 15.0
        let rawShares = try await manager.listShares(enumerateHidden: false)
        return rawShares
            .map { SMBShareInfo(name: $0.name, comment: $0.comment) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func testShareDirect(
        server: SMBServer,
        share: String,
        path: String = "",
        passwordOverride: String? = nil
    ) async throws -> Int {
        guard let url = server.smbURL else {
            throw SMBServiceError.invalidServerURL
        }
        guard !share.isEmpty else {
            throw SMBServiceError.emptyShareName
        }
        let password = passwordOverride ?? KeychainStore.loadPassword(for: server.id)
        let credential: URLCredential?
        if server.isGuest {
            credential = URLCredential(user: "guest", password: "", persistence: .forSession)
        } else {
            credential = URLCredential(user: server.username, password: password, persistence: .forSession)
        }
        guard let manager = SMB2Manager(url: url, domain: server.domain, credential: credential) else {
            throw SMBServiceError.invalidServerURL
        }
        manager.timeout = 15.0
        try await manager.connectShare(name: share)
        defer { manager.disconnectShare(gracefully: false, completionHandler: nil) }
        let items = try await manager.contentsOfDirectory(atPath: SMBPath.normalize(path), recursive: false)
        return items.count
    }

    // MARK: - Directory Listing

    func listDirectory(
        server: SMBServer,
        share: String,
        path: String,
        recursive: Bool = false,
        priority: SMBTaskPriority = .high
    ) async throws -> [SMBEntry] {
        guard !share.isEmpty else { throw SMBServiceError.emptyShareName }
        let cleanPath = SMBPath.normalize(path)
        let pool = poolFor(server: server, share: share)

        return try await pool.withControlSlot(priority: priority) { slot in
            try await slot.performWithRetry { manager in
                let rawItems = try await manager.contentsOfDirectory(atPath: cleanPath, recursive: recursive)
                return Self.parseDirectoryItems(
                    rawItems,
                    serverID: server.id,
                    share: share,
                    basePath: cleanPath,
                    recursive: recursive
                )
            }
        }
    }

    /// Runs folder cover discovery on the concurrent data slot pool at `.high` priority so covers
    /// resolve in parallel ahead of grid thumbnails without ever blocking the dedicated navigation control slot.
    /// If a folder only contains subfolders, peeks up to 2 child folders one level deeper to find a cover image.
    func discoverFolderCover(
        server: SMBServer,
        share: String,
        folderPath: String
    ) async throws -> (cover: SMBEntry?, directChildren: [SMBEntry]) {
        guard !share.isEmpty else { throw SMBServiceError.emptyShareName }
        let cleanPath = SMBPath.normalize(folderPath)
        let pool = poolFor(server: server, share: share)

        return try await pool.withDataSlot(priority: .high) { slot in
            try await slot.performWithRetry { manager in
                try Task.checkCancellation()
                let rawItems = try await manager.contentsOfDirectory(atPath: cleanPath, recursive: false)
                let children = Self.parseDirectoryItems(
                    rawItems,
                    serverID: server.id,
                    share: share,
                    basePath: cleanPath,
                    recursive: false
                )

                if let directCover = children
                    .filter(\.isMedia)
                    .sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
                    .first {
                    return (directCover, children)
                }

                // Fallback: folder contains only subfolders — check first few subfolders for a cover image
                let nestedFolders = children
                    .filter(\.isFolder)
                    .sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
                    .prefix(3)

                for sub in nestedFolders {
                    try Task.checkCancellation()
                    guard let subRaw = try? await manager.contentsOfDirectory(atPath: sub.path, recursive: false) else {
                        continue
                    }
                    let subEntries = Self.parseDirectoryItems(
                        subRaw,
                        serverID: server.id,
                        share: share,
                        basePath: sub.path,
                        recursive: false
                    )
                    if let nestedCover = subEntries
                        .filter(\.isMedia)
                        .sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
                        .first {
                        return (nestedCover, children)
                    }
                }

                return (nil, children)
            }
        }
    }

    private static func parseDirectoryItems(
        _ rawItems: [[URLResourceKey: Any]],
        serverID: UUID,
        share: String,
        basePath: String,
        recursive: Bool
    ) -> [SMBEntry] {
        var parsed: [SMBEntry] = []
        parsed.reserveCapacity(rawItems.count)

        for dict in rawItems {
            guard let name = dict.name else { continue }
            let isDir = dict.isDirectory
            guard let kind = SMBEntry.classify(name: name, isDirectory: isDir) else { continue }

            let fullPath: String
            if recursive, let rawPath = dict.path {
                fullPath = SMBPath.normalize(rawPath)
            } else {
                fullPath = SMBPath.join(basePath, name)
            }
            let parentPath = SMBPath.parent(of: fullPath)
            let size = dict.fileSize ?? 0
            let modified = dict.contentModificationDate ?? dict.creationDate ?? Date.distantPast

            parsed.append(
                SMBEntry(
                    serverID: serverID,
                    share: share,
                    path: fullPath,
                    parentPath: parentPath,
                    name: name,
                    kind: kind,
                    fileSize: size,
                    modifiedAt: modified
                )
            )
        }
        return parsed
    }

    // MARK: - Streaming Read with Early Abort (for EXIF / GIF First-Frame Thumbnails)

    /// Streams chunks sequentially from SMB starting at offset 0.
    /// `onChunk` receives `(chunk, totalBytes)` and returns `true` to keep reading or `false` to abort immediately.
    func streamFile(
        server: SMBServer,
        share: String,
        path: String,
        priority: SMBTaskPriority,
        onChunk: @escaping @Sendable (_ chunk: Data, _ totalBytes: Int64) -> Bool
    ) async throws {
        guard !share.isEmpty else { throw SMBServiceError.emptyShareName }
        let cleanPath = SMBPath.normalize(path)
        let pool = poolFor(server: server, share: share)

        try await pool.withDataSlot(priority: priority) { slot in
            try await slot.performWithRetry { manager in
                let cancelState = OSAllocatedUnfairLock(initialState: false)
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        manager.contents(
                            atPath: cleanPath,
                            offset: 0,
                            fetchedData: { _, total, data in
                                let isCancelled = cancelState.withLock { $0 }
                                if isCancelled { return false }
                                return onChunk(data, total)
                            },
                            completionHandler: { error in
                                let isCancelled = cancelState.withLock { $0 }
                                if isCancelled {
                                    continuation.resume(throwing: CancellationError())
                                } else if let error {
                                    continuation.resume(throwing: error)
                                } else {
                                    continuation.resume(returning: ())
                                }
                            }
                        )
                    }
                } onCancel: {
                    cancelState.withLock { $0 = true }
                }
            }
        }
    }

    // MARK: - Direct File Download to Disk (for Full-Res Images & Large GIFs)

    func downloadFile(
        server: SMBServer,
        share: String,
        path: String,
        to localURL: URL,
        priority: SMBTaskPriority = .high,
        onProgress: (@Sendable (_ receivedBytes: Int64, _ totalBytes: Int64) -> Void)? = nil
    ) async throws {
        guard !share.isEmpty else { throw SMBServiceError.emptyShareName }
        let cleanPath = SMBPath.normalize(path)
        let pool = poolFor(server: server, share: share)

        try await pool.withDataSlot(priority: priority) { slot in
            try await slot.performWithRetry { manager in
                let cancelState = OSAllocatedUnfairLock(initialState: false)
                try await withTaskCancellationHandler {
                    try await manager.downloadItem(
                        atPath: cleanPath,
                        to: localURL,
                        progress: { bytes, total in
                            let isCancelled = cancelState.withLock { $0 }
                            if isCancelled { return false }
                            onProgress?(bytes, total)
                            return true
                        }
                    )
                    if cancelState.withLock({ $0 }) {
                        throw CancellationError()
                    }
                } onCancel: {
                    cancelState.withLock { $0 = true }
                }
            }
        }
    }

    // MARK: - Helpers

    private func poolFor(server: SMBServer, share: String) -> ShareConnectionPool {
        let key = PoolKey(serverID: server.id, share: share)
        if let existing = pools[key] {
            return existing
        }
        let password = KeychainStore.loadPassword(for: server.id)
        let pool = ShareConnectionPool(
            server: server,
            share: share,
            password: password,
            maxDataSlots: maxConnectionsPerShare
        )
        pools[key] = pool
        return pool
    }
}
