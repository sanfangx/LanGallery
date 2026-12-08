import Foundation

actor DiskLRUCache {
    private let directoryURL: URL
    private let fileManager = FileManager.default
    private var maxBytes: Int64
    private var writeCountSinceTrim = 0

    init(folderName: String, maxBytes: Int64) {
        let cachesRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.directoryURL = cachesRoot.appendingPathComponent("LanGallery", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
        self.maxBytes = max(16 * 1024 * 1024, maxBytes)
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    }

    func updateMaxBytes(_ newLimit: Int64) {
        maxBytes = max(16 * 1024 * 1024, newLimit)
        trimIfNeeded()
    }

    func fileURL(forKey key: String) -> URL {
        let safe = key.replacingOccurrences(of: "/", with: "_")
        return directoryURL.appendingPathComponent(safe, isDirectory: false)
    }

    func existingFileURL(forKey key: String) -> URL? {
        let url = fileURL(forKey: key)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        touch(url)
        return url
    }

    func data(forKey key: String) -> Data? {
        guard let url = existingFileURL(forKey: key) else { return nil }
        return try? Data(contentsOf: url, options: .mappedIfSafe)
    }

    func store(data: Data, forKey key: String) -> URL? {
        let dest = fileURL(forKey: key)
        let temp = directoryURL.appendingPathComponent("tmp_\(UUID().uuidString)")
        do {
            try data.write(to: temp, options: .atomic)
            if fileManager.fileExists(atPath: dest.path) {
                try? fileManager.removeItem(at: dest)
            }
            try fileManager.moveItem(at: temp, to: dest)
            recordWriteAndMaybeTrim()
            return dest
        } catch {
            try? fileManager.removeItem(at: temp)
            return nil
        }
    }

    func moveDownloadedFile(from sourceURL: URL, forKey key: String) throws -> URL {
        let dest = fileURL(forKey: key)
        if fileManager.fileExists(atPath: dest.path) {
            try? fileManager.removeItem(at: dest)
        }
        try fileManager.moveItem(at: sourceURL, to: dest)
        touch(dest)
        recordWriteAndMaybeTrim()
        return dest
    }

    func makeTempFileURL(extension ext: String = "tmp") -> URL {
        let cleanExt = ext.isEmpty ? "tmp" : ext
        return directoryURL.appendingPathComponent("dl_\(UUID().uuidString).\(cleanExt)")
    }

    func remove(forKey key: String) {
        let url = fileURL(forKey: key)
        try? fileManager.removeItem(at: url)
    }

    func clearAll() {
        guard let items = try? fileManager.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil) else {
            return
        }
        for item in items {
            try? fileManager.removeItem(at: item)
        }
    }

    func totalUsageBytes() -> Int64 {
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey]
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for url in urls {
            guard !url.lastPathComponent.hasPrefix("tmp_"),
                  !url.lastPathComponent.hasPrefix("dl_") else { continue }
            if let values = try? url.resourceValues(forKeys: Set(keys)),
               values.isRegularFile == true,
               let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    func cleanupOrphanTempFiles() {
        guard let urls = try? fileManager.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil) else {
            return
        }
        for url in urls where url.lastPathComponent.hasPrefix("tmp_") || url.lastPathComponent.hasPrefix("dl_") {
            try? fileManager.removeItem(at: url)
        }
    }

    private func touch(_ url: URL) {
        try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    private func recordWriteAndMaybeTrim() {
        writeCountSinceTrim += 1
        if writeCountSinceTrim >= 25 {
            writeCountSinceTrim = 0
            trimIfNeeded()
        }
    }

    func trimIfNeeded() {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        struct FileMeta {
            let url: URL
            let size: Int64
            let date: Date
        }

        var entries: [FileMeta] = []
        var totalSize: Int64 = 0
        for url in urls {
            guard !url.lastPathComponent.hasPrefix("tmp_"),
                  !url.lastPathComponent.hasPrefix("dl_") else { continue }
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else { continue }
            let size = Int64(values.fileSize ?? 0)
            let date = values.contentModificationDate ?? .distantPast
            totalSize += size
            entries.append(FileMeta(url: url, size: size, date: date))
        }

        guard totalSize > maxBytes else { return }
        let targetBytes = Int64(Double(maxBytes) * 0.85)
        entries.sort { $0.date < $1.date }

        for item in entries {
            if totalSize <= targetBytes { break }
            if (try? fileManager.removeItem(at: item.url)) != nil {
                totalSize -= item.size
            }
        }
    }
}
