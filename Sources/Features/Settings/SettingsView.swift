import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var settings = AppSettings.shared

    @State private var thumbUsageBytes: Int64 = 0
    @State private var fullUsageBytes: Int64 = 0
    @State private var isCalculating = true
    @State private var statusBanner: String?

    private let thumbLimitOptions = [256, 512, 1024, 2048, 4096]
    private let fullLimitOptions = [256, 512, 1024, 2048]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Label("缩略图缓存占用", systemImage: "photo.stack")
                        Spacer()
                        Text(isCalculating ? "计算中..." : Formatters.fileSize(thumbUsageBytes))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    HStack {
                        Label("原图 / GIF 缓存占用", systemImage: "doc.richtext")
                        Spacer()
                        Text(isCalculating ? "计算中..." : Formatters.fileSize(fullUsageBytes))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }

                    Picker("缩略图缓存上限", selection: $settings.thumbnailCacheLimitMB) {
                        ForEach(thumbLimitOptions, id: \.self) { mb in
                            Text(mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB").tag(mb)
                        }
                    }

                    Picker("原图缓存上限", selection: $settings.fullImageCacheLimitMB) {
                        ForEach(fullLimitOptions, id: \.self) { mb in
                            Text(mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB").tag(mb)
                        }
                    }

                    Button(role: .destructive) {
                        Task {
                            await MediaPipeline.shared.clearThumbnailCache()
                            await refreshCacheUsage()
                            showBanner("已清空缩略图缓存")
                        }
                    } label: {
                        Label("清空缩略图缓存", systemImage: "trash")
                    }

                    Button(role: .destructive) {
                        Task {
                            await MediaPipeline.shared.clearFullImageCache()
                            await refreshCacheUsage()
                            showBanner("已清空原图与 GIF 缓存")
                        }
                    } label: {
                        Label("清空原图与 GIF 缓存", systemImage: "trash")
                    }

                    Button(role: .destructive) {
                        Task {
                            await AppDatabase.shared.clearDirectoryCache()
                            showBanner("已清空目录本地索引缓存")
                        }
                    } label: {
                        Label("清空目录索引缓存", systemImage: "folder.badge.minus")
                    }
                } header: {
                    Text("本地缓存（LRU 自动淘汰）")
                } footer: {
                    Text("1 万张缩略图全部缓存后仅约占用 250MB 左右，保留缩略图缓存可实现秒开相册体验。")
                }

                Section {
                    Picker("缩略图清晰度", selection: $settings.thumbnailResolution) {
                        ForEach(ThumbnailResolution.allCases) { res in
                            Text(res.title).tag(res)
                        }
                    }

                    Picker("默认排序方式", selection: $settings.defaultSortOption) {
                        ForEach(SortOption.allCases) { opt in
                            Text(opt.title).tag(opt)
                        }
                    }

                    Stepper("SMB 并发连接数：\(settings.smbMaxConnections)", value: $settings.smbMaxConnections, in: 2...6)

                    Stepper("全屏前后预加载：\(settings.preloadAdjacentCount) 张", value: $settings.preloadAdjacentCount, in: 0...3)
                } header: {
                    Text("性能与浏览体验")
                } footer: {
                    Text("局域网 Wi-Fi 良好时，4 条并发连接 + 前后各预加载 2 张原图可兼顾首屏速度与流畅切图。")
                }

                if let statusBanner {
                    Section {
                        Label(statusBanner, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                }

                Section("关于 LanGallery") {
                    HStack {
                        Text("版本")
                        Spacer()
                        Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("协议内核")
                        Spacer()
                        Text("SMB2 / SMB3 (AMSMB2 / libsmb2)")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                await refreshCacheUsage()
            }
            .onChange(of: settings.thumbnailCacheLimitMB) { _ in syncPipelineSettings() }
            .onChange(of: settings.fullImageCacheLimitMB) { _ in syncPipelineSettings() }
            .onChange(of: settings.thumbnailResolution) { _ in syncPipelineSettings() }
            .onChange(of: settings.smbMaxConnections) { newCount in
                Task { await SMBService.shared.updateMaxConnections(newCount) }
            }
        }
    }

    private func refreshCacheUsage() async {
        isCalculating = true
        let usage = await MediaPipeline.shared.cacheUsageBytes()
        thumbUsageBytes = usage.thumbnails
        fullUsageBytes = usage.fullImages
        isCalculating = false
    }

    private func syncPipelineSettings() {
        Task {
            await MediaPipeline.shared.updateSettings(
                thumbnailLimitMB: settings.thumbnailCacheLimitMB,
                fullImageLimitMB: settings.fullImageCacheLimitMB,
                thumbnailResolution: settings.thumbnailResolution
            )
            await refreshCacheUsage()
        }
    }

    private func showBanner(_ message: String) {
        statusBanner = message
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if statusBanner == message {
                statusBanner = nil
            }
        }
    }
}
