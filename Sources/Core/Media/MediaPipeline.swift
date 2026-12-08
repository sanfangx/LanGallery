import Foundation
import ImageIO
import os
import UIKit

// MARK: - Reference-Counted In-Flight Deduplicator

private actor InFlightCoordinator<Value: Sendable> {
    private final class Entry {
        let task: Task<Value, Error>
        var waiters: Int = 1
        init(task: Task<Value, Error>) {
            self.task = task
        }
    }

    private var entries: [String: Entry] = [:]

    func run(
        key: String,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let entry: Entry
        if let existing = entries[key] {
            existing.waiters += 1
            entry = existing
        } else {
            let task = Task<Value, Error> {
                try await operation()
            }
            let created = Entry(task: task)
            entries[key] = created
            entry = created
        }

        let cancelledFlag = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            do {
                let value = try await entry.task.value
                finishWaiter(key: key, entry: entry, wasCancelled: false)
                return value
            } catch {
                finishWaiter(key: key, entry: entry, wasCancelled: cancelledFlag.withLock { $0 })
                throw error
            }
        } onCancel: {
            cancelledFlag.withLock { $0 = true }
            Task {
                await self.handleWaiterCancelled(key: key, entry: entry)
            }
        }
    }

    private func handleWaiterCancelled(key: String, entry: Entry) {
        guard entries[key] === entry else { return }
        entry.waiters -= 1
        if entry.waiters <= 0 {
            entries.removeValue(forKey: key)
            entry.task.cancel()
        }
    }

    private func finishWaiter(key: String, entry: Entry, wasCancelled: Bool) {
        guard entries[key] === entry else { return }
        if !wasCancelled {
            entry.waiters -= 1
        }
        if entry.waiters <= 0 {
            entries.removeValue(forKey: key)
        }
    }
}

private final class GIFStreamBox: @unchecked Sendable {
    var buffer = Data()
    let source = CGImageSourceCreateIncremental(nil)
    var extractedImage: UIImage?
    var lastCheckedSize = 0
}

private final class EXIFStreamBox: @unchecked Sendable {
    var buffer = Data()
    var checked64K = false
    var checked128K = false
    var extractedImage: UIImage?
}

// MARK: - Media Pipeline (Thumbnails + Full Images + Preloading)

final class MediaPipeline: @unchecked Sendable {
    static let shared = MediaPipeline()

    private let memoryThumbCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 900
        cache.totalCostLimit = 90 * 1024 * 1024 // ~90 MB decoded thumbs in RAM
        return cache
    }()

    let thumbnailDiskCache: DiskLRUCache
    let fullImageDiskCache: DiskLRUCache

    private let thumbCoordinator = InFlightCoordinator<UIImage?>()
    private let fullImageCoordinator = InFlightCoordinator<URL>()
    private let preloadTasksLock = OSAllocatedUnfairLock(initialState: [String: Task<Void, Never>]())
    private let maxPixelLock = OSAllocatedUnfairLock(initialState: 320)

    private init() {
        let defaults = UserDefaults.standard
        let thumbMB = defaults.integer(forKey: "settings.thumbnailCacheLimitMB")
        let fullMB = defaults.integer(forKey: "settings.fullImageCacheLimitMB")
        let thumbLimit = Int64(thumbMB > 0 ? thumbMB : 1024) * 1024 * 1024
        let fullLimit = Int64(fullMB > 0 ? fullMB : 512) * 1024 * 1024

        self.thumbnailDiskCache = DiskLRUCache(folderName: "Thumbnails", maxBytes: thumbLimit)
        self.fullImageDiskCache = DiskLRUCache(folderName: "FullImages", maxBytes: fullLimit)

        if let rawRes = defaults.string(forKey: "settings.thumbnailResolution"),
           let res = ThumbnailResolution(rawValue: rawRes) {
            maxPixelLock.withLock { $0 = res.maxPixelSize }
        }

        Task.detached(priority: .utility) { [thumbnailDiskCache, fullImageDiskCache] in
            await thumbnailDiskCache.cleanupOrphanTempFiles()
            await fullImageDiskCache.cleanupOrphanTempFiles()
        }
    }

    func updateSettings(
        thumbnailLimitMB: Int,
        fullImageLimitMB: Int,
        thumbnailResolution: ThumbnailResolution
    ) async {
        maxPixelLock.withLock { $0 = thumbnailResolution.maxPixelSize }
        await thumbnailDiskCache.updateMaxBytes(Int64(thumbnailLimitMB) * 1024 * 1024)
        await fullImageDiskCache.updateMaxBytes(Int64(fullImageLimitMB) * 1024 * 1024)
    }

    // MARK: - Synchronous L1 Memory Check (Zero-Flicker UICollectionView)

    func cachedMemoryThumbnail(for entry: SMBEntry) -> UIImage? {
        memoryThumbCache.object(forKey: entry.thumbnailCacheKey as NSString)
    }

    // MARK: - Async Thumbnail Loading

    func thumbnail(
        for entry: SMBEntry,
        server: SMBServer?,
        priority: SMBTaskPriority = .normal
    ) async throws -> UIImage? {
        guard entry.isMedia else { return nil }
        let key = entry.thumbnailCacheKey

        // 1. L1 Memory Cache
        if let mem = memoryThumbCache.object(forKey: key as NSString) {
            return mem
        }

        return try await thumbCoordinator.run(key: key) { [self] in
            try Task.checkCancellation()

            // Re-check L1
            if let mem = memoryThumbCache.object(forKey: key as NSString) {
                return mem
            }

            let targetPixels = maxPixelLock.withLock { $0 }

            // 2. L2 Thumbnail Disk Cache
            if let thumbURL = await thumbnailDiskCache.existingFileURL(forKey: key) {
                if let image = ImageDecoder.downsample(fileURL: thumbURL, maxPixelSize: targetPixels) {
                    storeInMemoryCache(image, key: key)
                    return image
                }
            }

            // 3. Local Full-Image Cache Hit (no SMB read needed!)
            if let fullURL = await fullImageDiskCache.existingFileURL(forKey: entry.fullImageCacheKey) {
                if let image = ImageDecoder.downsample(fileURL: fullURL, maxPixelSize: targetPixels) {
                    await persistThumbnail(image, key: key)
                    return image
                }
            }

            // 4. Remote SMB Fetch with Early-Abort Streaming
            guard let server else { return nil }
            let image = try await fetchRemoteThumbnail(
                entry: entry,
                server: server,
                maxPixelSize: targetPixels,
                priority: priority
            )
            if let image {
                await persistThumbnail(image, key: key)
            }
            return image
        }
    }

    private func fetchRemoteThumbnail(
        entry: SMBEntry,
        server: SMBServer,
        maxPixelSize: Int,
        priority: SMBTaskPriority
    ) async throws -> UIImage? {
        if entry.isGIF {
            return try await fetchGIFFirstFrameThumbnail(
                entry: entry,
                server: server,
                maxPixelSize: maxPixelSize,
                priority: priority
            )
        } else if entry.supportsEmbeddedEXIFThumbnail {
            return try await fetchEXIFOrFullThumbnail(
                entry: entry,
                server: server,
                maxPixelSize: maxPixelSize,
                priority: priority
            )
        } else {
            return try await fetchFullStreamThumbnail(
                entry: entry,
                server: server,
                maxPixelSize: maxPixelSize,
                priority: priority
            )
        }
    }

    /// Streams GIF bytes incrementally and immediately aborts SMB read the moment Frame 0 finishes decoding.
    private func fetchGIFFirstFrameThumbnail(
        entry: SMBEntry,
        server: SMBServer,
        maxPixelSize: Int,
        priority: SMBTaskPriority
    ) async throws -> UIImage? {
        let box = OSAllocatedUnfairLock(initialState: GIFStreamBox())
        // Cap thumbnail stream at 12 MB to prevent runaway RAM for absurdly huge non-standard files
        let maxStreamBytes = 12 * 1024 * 1024

        try await SMBService.shared.streamFile(
            server: server,
            share: entry.share,
            path: entry.path,
            priority: priority
        ) { chunk, _ in
            return box.withLock { state in
                state.buffer.append(chunk)
                let count = state.buffer.count
                // Update incremental image source periodically (every >= 32KB or initial chunk)
                if count - state.lastCheckedSize >= 32_768 || state.lastCheckedSize == 0 {
                    state.lastCheckedSize = count
                    CGImageSourceUpdateData(state.source, state.buffer as CFData, false)
                    let frameStatus = CGImageSourceGetStatusAtIndex(state.source, 0)
                    if frameStatus == .statusComplete {
                        if let img = ImageDecoder.downsample(source: state.source, maxPixelSize: maxPixelSize) {
                            state.extractedImage = img
                            return false // Early abort! Stop downloading frames 2..N
                        }
                    }
                }
                return count < maxStreamBytes
            }
        }

        try Task.checkCancellation()

        return box.withLock { state in
            if let already = state.extractedImage {
                return already
            }
            guard !state.buffer.isEmpty else { return nil }
            CGImageSourceUpdateData(state.source, state.buffer as CFData, true)
            if let img = ImageDecoder.downsample(source: state.source, maxPixelSize: maxPixelSize) {
                return img
            }
            return ImageDecoder.downsample(data: state.buffer, maxPixelSize: maxPixelSize)
        }
    }

    /// Streams JPEG/HEIC/RAW headers first (64KB -> 128KB) to extract embedded EXIF thumbnail and abort early.
    /// Falls back cleanly to full streaming downsample if no embedded EXIF thumbnail exists.
    private func fetchEXIFOrFullThumbnail(
        entry: SMBEntry,
        server: SMBServer,
        maxPixelSize: Int,
        priority: SMBTaskPriority
    ) async throws -> UIImage? {
        let box = OSAllocatedUnfairLock(initialState: EXIFStreamBox())
        let maxFallbackBytes = 32 * 1024 * 1024

        try await SMBService.shared.streamFile(
            server: server,
            share: entry.share,
            path: entry.path,
            priority: priority
        ) { chunk, _ in
            return box.withLock { state in
                state.buffer.append(chunk)
                let size = state.buffer.count

                if !state.checked64K && size >= 65_536 {
                    state.checked64K = true
                    if let thumb = ImageDecoder.extractEmbeddedEXIFThumbnail(
                        from: state.buffer,
                        minShortEdge: 110,
                        maxPixelSize: maxPixelSize
                    ) {
                        state.extractedImage = thumb
                        return false // Early abort after ~64KB!
                    }
                } else if !state.checked128K && size >= 131_072 {
                    state.checked128K = true
                    if let thumb = ImageDecoder.extractEmbeddedEXIFThumbnail(
                        from: state.buffer,
                        minShortEdge: 110,
                        maxPixelSize: maxPixelSize
                    ) {
                        state.extractedImage = thumb
                        return false // Early abort after ~128KB!
                    }
                }

                return size < maxFallbackBytes
            }
        }

        try Task.checkCancellation()

        return box.withLock { state in
            if let thumb = state.extractedImage {
                return thumb
            }
            guard !state.buffer.isEmpty else { return nil }
            return ImageDecoder.downsample(data: state.buffer, maxPixelSize: maxPixelSize)
        }
    }

    /// Streams PNG/WebP/BMP/AVIF files with instant scroll cancellation and hardware downsampling.
    private func fetchFullStreamThumbnail(
        entry: SMBEntry,
        server: SMBServer,
        maxPixelSize: Int,
        priority: SMBTaskPriority
    ) async throws -> UIImage? {
        let box = OSAllocatedUnfairLock(initialState: Data())
        let maxBytes = 32 * 1024 * 1024

        try await SMBService.shared.streamFile(
            server: server,
            share: entry.share,
            path: entry.path,
            priority: priority
        ) { chunk, _ in
            return box.withLock { buffer in
                buffer.append(chunk)
                return buffer.count < maxBytes
            }
        }

        try Task.checkCancellation()
        let data = box.withLock { $0 }
        guard !data.isEmpty else { return nil }
        return ImageDecoder.downsample(data: data, maxPixelSize: maxPixelSize)
    }

    // MARK: - Full-Resolution Image / GIF Download

    func cachedFullImageURL(for entry: SMBEntry) async -> URL? {
        await fullImageDiskCache.existingFileURL(forKey: entry.fullImageCacheKey)
    }

    func fullImageFileURL(
        for entry: SMBEntry,
        server: SMBServer,
        priority: SMBTaskPriority = .high,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        let key = entry.fullImageCacheKey

        if let cached = await fullImageDiskCache.existingFileURL(forKey: key) {
            onProgress?(1.0)
            return cached
        }

        return try await fullImageCoordinator.run(key: key) { [self] in
            if let cached = await fullImageDiskCache.existingFileURL(forKey: key) {
                onProgress?(1.0)
                return cached
            }

            let tempURL = await fullImageDiskCache.makeTempFileURL(extension: entry.fileExtension)
            do {
                try await SMBService.shared.downloadFile(
                    server: server,
                    share: entry.share,
                    path: entry.path,
                    to: tempURL,
                    priority: priority,
                    onProgress: { received, total in
                        let denom = total > 0 ? total : entry.fileSize
                        if denom > 0 {
                            let fraction = min(max(Double(received) / Double(denom), 0.0), 0.99)
                            onProgress?(fraction)
                        }
                    }
                )
                try Task.checkCancellation()
                let finalURL = try await fullImageDiskCache.moveDownloadedFile(from: tempURL, forKey: key)
                onProgress?(1.0)

                // Opportunistically warm thumbnail cache from downloaded full file
                let thumbKey = entry.thumbnailCacheKey
                if memoryThumbCache.object(forKey: thumbKey as NSString) == nil {
                    let maxPx = maxPixelLock.withLock { $0 }
                    if let thumb = ImageDecoder.downsample(fileURL: finalURL, maxPixelSize: maxPx) {
                        await persistThumbnail(thumb, key: thumbKey)
                    }
                }
                return finalURL
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
                throw error
            }
        }
    }

    // MARK: - Viewer Adjacent Preloading

    func updatePreloads(entries: [SMBEntry], server: SMBServer) {
        let desiredKeys = Set(entries.map(\.fullImageCacheKey))

        preloadTasksLock.withLock { tasks in
            for (key, task) in tasks where !desiredKeys.contains(key) {
                task.cancel()
                tasks.removeValue(forKey: key)
            }
            for entry in entries {
                let key = entry.fullImageCacheKey
                guard tasks[key] == nil else { continue }
                tasks[key] = Task.detached(priority: .utility) { [weak self] in
                    guard let self else { return }
                    _ = try? await self.fullImageFileURL(for: entry, server: server, priority: .low)
                    self.preloadTasksLock.withLock { $0.removeValue(forKey: key) }
                }
            }
        }
    }

    func cancelAllPreloads() {
        preloadTasksLock.withLock { tasks in
            for task in tasks.values {
                task.cancel()
            }
            tasks.removeAll()
        }
    }

    // MARK: - Cache Management

    func clearThumbnailCache() async {
        memoryThumbCache.removeAllObjects()
        await thumbnailDiskCache.clearAll()
    }

    func clearFullImageCache() async {
        await fullImageDiskCache.clearAll()
    }

    func cacheUsageBytes() async -> (thumbnails: Int64, fullImages: Int64) {
        async let thumbBytes = thumbnailDiskCache.totalUsageBytes()
        async let fullBytes = fullImageDiskCache.totalUsageBytes()
        return await (thumbBytes, fullBytes)
    }

    // MARK: - Private Helpers

    private func storeInMemoryCache(_ image: UIImage, key: String) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        memoryThumbCache.setObject(image, forKey: key as NSString, cost: max(cost, 1))
    }

    private func persistThumbnail(_ image: UIImage, key: String) async {
        storeInMemoryCache(image, key: key)
        if let jpegData = image.jpegData(compressionQuality: 0.82) {
            _ = await thumbnailDiskCache.store(data: jpegData, forKey: key)
        }
    }
}
