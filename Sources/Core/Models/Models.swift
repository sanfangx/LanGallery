import CryptoKit
import Foundation

// MARK: - Path Utilities

enum SMBPath {
    static func normalize(_ raw: String) -> String {
        let replaced = raw.replacingOccurrences(of: "\\", with: "/")
        let parts = replaced
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        return parts.joined(separator: "/")
    }

    static func join(_ base: String, _ component: String) -> String {
        let cleanBase = normalize(base)
        let cleanComp = normalize(component)
        if cleanBase.isEmpty { return cleanComp }
        if cleanComp.isEmpty { return cleanBase }
        return "\(cleanBase)/\(cleanComp)"
    }

    static func parent(of path: String) -> String {
        let clean = normalize(path)
        guard let idx = clean.lastIndex(of: "/") else { return "" }
        return String(clean[..<idx])
    }

    static func lastComponent(of path: String) -> String {
        let clean = normalize(path)
        guard let idx = clean.lastIndex(of: "/") else { return clean }
        return String(clean[clean.index(after: idx)...])
    }

    static func displayTitle(share: String, path: String) -> String {
        let clean = normalize(path)
        return clean.isEmpty ? share : lastComponent(of: clean)
    }

    static func breadcrumbs(share: String, path: String) -> [(title: String, path: String)] {
        var result: [(String, String)] = [(share, "")]
        let clean = normalize(path)
        guard !clean.isEmpty else { return result }
        var running = ""
        for comp in clean.split(separator: "/").map(String.init) {
            running = running.isEmpty ? comp : "\(running)/\(comp)"
            result.append((comp, running))
        }
        return result
    }
}

// MARK: - Server & Share

struct SMBServer: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var name: String
    var host: String
    var port: Int
    var username: String
    var isGuest: Bool
    var domain: String
    var defaultShare: String
    var defaultSubpath: String
    var createdAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        host: String,
        port: Int = 445,
        username: String = "",
        isGuest: Bool = true,
        domain: String = "",
        defaultShare: String = "",
        defaultSubpath: String = "",
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.username = username
        self.isGuest = isGuest
        self.domain = domain
        self.defaultShare = defaultShare
        self.defaultSubpath = SMBPath.normalize(defaultSubpath)
        self.createdAt = createdAt
    }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? host : trimmed
    }

    var smbURL: URL? {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "smb"
        components.host = trimmedHost
        if port > 0 && port != 445 {
            components.port = port
        }
        return components.url
    }

    var connectionSummary: String {
        let hostPart = port == 445 ? host : "\(host):\(port)"
        if !defaultShare.isEmpty {
            return "\(hostPart)/\(defaultShare)"
        }
        return hostPart
    }
}

struct SMBShareInfo: Identifiable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let comment: String
}

// MARK: - Media Entries

enum MediaKind: String, Codable, Hashable, Sendable {
    case folder
    case image
    case gif
}

struct SMBEntry: Identifiable, Codable, Hashable, Sendable {
    let serverID: UUID
    let share: String
    let path: String
    let parentPath: String
    let name: String
    let kind: MediaKind
    let fileSize: Int64
    let modifiedAt: Date

    var id: String {
        "\(serverID.uuidString)|\(share)|\(path)"
    }

    var isFolder: Bool { kind == .folder }
    var isGIF: Bool { kind == .gif }
    var isMedia: Bool { kind == .image || kind == .gif }

    var fileExtension: String {
        (name as NSString).pathExtension.lowercased()
    }

    var supportsEmbeddedEXIFThumbnail: Bool {
        switch fileExtension {
        case "jpg", "jpeg", "heic", "heif", "tif", "tiff", "dng", "cr2", "cr3", "arw", "nef", "raf", "orf", "rw2":
            return true
        default:
            return false
        }
    }

    var cacheFingerprint: String {
        let raw = "\(serverID.uuidString)|\(share)|\(path)|\(fileSize)|\(Int64(modifiedAt.timeIntervalSince1970))"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    var thumbnailCacheKey: String {
        "\(cacheFingerprint)_thumb.jpg"
    }

    var fullImageCacheKey: String {
        let ext = fileExtension.isEmpty ? "bin" : fileExtension
        return "\(cacheFingerprint)_full.\(ext)"
    }

    static let supportedImageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "heic", "heif",
        "bmp", "tif", "tiff", "avif",
        "dng", "cr2", "cr3", "arw", "nef", "raf", "orf", "rw2"
    ]

    static let ignoredNames: Set<String> = [
        ".", "..", ".ds_store", "thumbs.db", "desktop.ini",
        "$recycle.bin", "system volume information", "@eadir", "#recycle"
    ]

    static func classify(name: String, isDirectory: Bool) -> MediaKind? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if ignoredNames.contains(lower) || trimmed.hasPrefix("._") || trimmed.hasPrefix(".") {
            return nil
        }
        if isDirectory {
            return .folder
        }
        let ext = (trimmed as NSString).pathExtension.lowercased()
        if ext == "gif" {
            return .gif
        }
        if supportedImageExtensions.contains(ext) {
            return .image
        }
        return nil
    }
}

// MARK: - Progress, Favorites, History

struct FolderProgress: Identifiable, Codable, Hashable, Sendable {
    let serverID: UUID
    let share: String
    let folderPath: String
    let lastItemPath: String
    let lastItemName: String
    let lastItemIndex: Int
    let totalItems: Int
    let updatedAt: Date

    var id: String {
        "\(serverID.uuidString)|\(share)|\(folderPath)"
    }

    var displayFolderName: String {
        SMBPath.displayTitle(share: share, path: folderPath)
    }
}

struct FavoriteRecord: Identifiable, Codable, Hashable, Sendable {
    let entry: SMBEntry
    let favoritedAt: Date

    var id: String { entry.id }
}

struct HistoryRecord: Identifiable, Codable, Hashable, Sendable {
    let entry: SMBEntry
    let viewedAt: Date

    var id: String { entry.id }
}

// MARK: - Browsing Preferences

enum SortOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case nameAscending
    case nameDescending
    case dateDescending
    case dateAscending
    case sizeDescending
    case sizeAscending

    var id: String { rawValue }

    var title: String {
        switch self {
        case .nameAscending: return "名称 A → Z"
        case .nameDescending: return "名称 Z → A"
        case .dateDescending: return "最新修改"
        case .dateAscending: return "最早修改"
        case .sizeDescending: return "体积从大到小"
        case .sizeAscending: return "体积从小到大"
        }
    }

    var systemImage: String {
        switch self {
        case .nameAscending, .nameDescending: return "textformat.abc"
        case .dateDescending, .dateAscending: return "clock"
        case .sizeDescending, .sizeAscending: return "internaldrive"
        }
    }

    func sort(_ items: [SMBEntry]) -> [SMBEntry] {
        items.sorted { lhs, rhs in
            switch self {
            case .nameAscending:
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .nameDescending:
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedDescending
            case .dateDescending:
                if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt > rhs.modifiedAt }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .dateAscending:
                if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt < rhs.modifiedAt }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .sizeDescending:
                if lhs.fileSize != rhs.fileSize { return lhs.fileSize > rhs.fileSize }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .sizeAscending:
                if lhs.fileSize != rhs.fileSize { return lhs.fileSize < rhs.fileSize }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
    }
}

enum MediaFilter: String, CaseIterable, Identifiable, Codable, Sendable {
    case all
    case staticOnly
    case gifOnly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "全部"
        case .staticOnly: return "静态图"
        case .gifOnly: return "仅 GIF"
        }
    }

    func matches(_ entry: SMBEntry) -> Bool {
        switch self {
        case .all: return entry.isMedia
        case .staticOnly: return entry.kind == .image
        case .gifOnly: return entry.kind == .gif
        }
    }
}

enum ThumbnailResolution: String, CaseIterable, Identifiable, Codable, Sendable {
    case standard
    case high

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return "标准（320px，更省空间）"
        case .high: return "高清（480px，更锐利）"
        }
    }

    var maxPixelSize: Int {
        switch self {
        case .standard: return 320
        case .high: return 480
        }
    }
}

// MARK: - App Settings

@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    private let defaults = UserDefaults.standard

    @Published var thumbnailCacheLimitMB: Int {
        didSet { defaults.set(thumbnailCacheLimitMB, forKey: Keys.thumbnailCacheLimitMB) }
    }
    @Published var fullImageCacheLimitMB: Int {
        didSet { defaults.set(fullImageCacheLimitMB, forKey: Keys.fullImageCacheLimitMB) }
    }
    @Published var gridColumns: Int {
        didSet { defaults.set(gridColumns, forKey: Keys.gridColumns) }
    }
    @Published var thumbnailResolution: ThumbnailResolution {
        didSet { defaults.set(thumbnailResolution.rawValue, forKey: Keys.thumbnailResolution) }
    }
    @Published var smbMaxConnections: Int {
        didSet { defaults.set(smbMaxConnections, forKey: Keys.smbMaxConnections) }
    }
    @Published var preloadAdjacentCount: Int {
        didSet { defaults.set(preloadAdjacentCount, forKey: Keys.preloadAdjacentCount) }
    }
    @Published var defaultSortOption: SortOption {
        didSet { defaults.set(defaultSortOption.rawValue, forKey: Keys.defaultSortOption) }
    }

    private enum Keys {
        static let thumbnailCacheLimitMB = "settings.thumbnailCacheLimitMB"
        static let fullImageCacheLimitMB = "settings.fullImageCacheLimitMB"
        static let gridColumns = "settings.gridColumns"
        static let thumbnailResolution = "settings.thumbnailResolution"
        static let smbMaxConnections = "settings.smbMaxConnections"
        static let preloadAdjacentCount = "settings.preloadAdjacentCount"
        static let defaultSortOption = "settings.defaultSortOption"
    }

    private init() {
        let thumbMB = defaults.integer(forKey: Keys.thumbnailCacheLimitMB)
        self.thumbnailCacheLimitMB = thumbMB > 0 ? thumbMB : 1024

        let fullMB = defaults.integer(forKey: Keys.fullImageCacheLimitMB)
        self.fullImageCacheLimitMB = fullMB > 0 ? fullMB : 512

        let cols = defaults.integer(forKey: Keys.gridColumns)
        self.gridColumns = (2...5).contains(cols) ? cols : 3

        if let raw = defaults.string(forKey: Keys.thumbnailResolution),
           let res = ThumbnailResolution(rawValue: raw) {
            self.thumbnailResolution = res
        } else {
            self.thumbnailResolution = .standard
        }

        let maxConn = defaults.integer(forKey: Keys.smbMaxConnections)
        self.smbMaxConnections = (2...6).contains(maxConn) ? maxConn : 4

        if defaults.object(forKey: Keys.preloadAdjacentCount) != nil {
            self.preloadAdjacentCount = min(max(defaults.integer(forKey: Keys.preloadAdjacentCount), 0), 3)
        } else {
            self.preloadAdjacentCount = 2
        }

        if let raw = defaults.string(forKey: Keys.defaultSortOption),
           let sort = SortOption(rawValue: raw) {
            self.defaultSortOption = sort
        } else {
            self.defaultSortOption = .nameAscending
        }
    }
}

// MARK: - Formatting Helpers

enum Formatters {
    static let byteCount: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    static let mediumDate: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    static func fileSize(_ bytes: Int64) -> String {
        byteCount.string(fromByteCount: max(0, bytes))
    }
}
