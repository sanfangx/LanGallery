import SwiftUI
import UIKit

struct FullScreenPhotoViewer: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: AppStore
    @ObservedObject private var settings = AppSettings.shared

    let items: [SMBEntry]
    let initialIndex: Int
    let folderPathForProgress: String?

    @StateObject private var pagerBridge = PhotoPagerControllerBridge()
    @State private var currentIndex: Int
    @State private var showChrome = true
    @State private var showingInfoSheet = false
    @State private var shareFileURL: URL?
    @State private var loadedFileURLs: [Int: URL] = [:]
    @State private var isSaving = false
    @State private var toastText: String?

    init(items: [SMBEntry], initialIndex: Int, folderPathForProgress: String? = nil) {
        self.items = items
        let clamped = min(max(initialIndex, 0), max(items.count - 1, 0))
        self.initialIndex = clamped
        self.folderPathForProgress = folderPathForProgress
        _currentIndex = State(initialValue: clamped)
    }

    private var currentEntry: SMBEntry? {
        items.indices.contains(currentIndex) ? items[currentIndex] : nil
    }

    var body: some View {
        ZStack {
            PhotoPagerRepresentable(
                items: items,
                initialIndex: initialIndex,
                serverResolver: { id in store.server(for: id) },
                preloadCount: settings.preloadAdjacentCount,
                bridge: pagerBridge,
                onPageChanged: { newIndex in
                    currentIndex = newIndex
                    recordCurrentViewed(index: newIndex)
                },
                onToggleChrome: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showChrome.toggle()
                    }
                },
                onDismiss: {
                    dismiss()
                },
                onActiveFileReady: { idx, url in
                    loadedFileURLs[idx] = url
                }
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                topOverlayBar
                Spacer()
                bottomOverlayBar
            }
            .opacity(showChrome ? 1 : 0)
            .allowsHitTesting(showChrome)

            if let toastText {
                VStack {
                    Spacer()
                    Text(toastText)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.82), in: Capsule())
                        .padding(.bottom, showChrome ? (items.count > 1 ? 150 : 92) : 34)
                }
                .transition(.opacity)
                .allowsHitTesting(false)
            }
        }
        .statusBarHidden(!showChrome)
        .onAppear {
            recordCurrentViewed(index: currentIndex)
        }
        .sheet(isPresented: $showingInfoSheet) {
            if let entry = currentEntry {
                PhotoInfoSheet(
                    entry: entry,
                    cachedFileURL: loadedFileURLs[currentIndex]
                )
                .presentationDetents([.medium, .large])
            }
        }
        .sheet(isPresented: Binding(
            get: { shareFileURL != nil },
            set: { if !$0 { shareFileURL = nil } }
        )) {
            if let url = shareFileURL {
                ActivityShareSheet(items: [url])
            }
        }
    }

    private var topOverlayBar: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("\(currentIndex + 1) / \(items.count)")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Color.white)

                    if currentEntry?.isGIF == true {
                        Text("GIF")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor, in: Capsule())
                    }
                }

                if let name = currentEntry?.name {
                    Text(name)
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.82))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer()

            Button {
                showingInfoSheet = true
            } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(Color.white)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 16)
        .background(
            LinearGradient(
                colors: [.black.opacity(0.72), .black.opacity(0.0)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .top)
        )
    }

    private var bottomOverlayBar: some View {
        VStack(spacing: 10) {
            if items.count > 1 {
                PhotoThumbnailScrubberView(
                    items: items,
                    currentIndex: currentIndex,
                    serverResolver: { id in store.server(for: id) },
                    onScrubIndex: { idx in
                        currentIndex = idx
                        pagerBridge.jumpTo(index: idx, deferFullLoad: true)
                    },
                    onScrubSettled: { idx in
                        currentIndex = idx
                        pagerBridge.jumpTo(index: idx, deferFullLoad: false)
                        recordCurrentViewed(index: idx)
                    },
                    onTapIndex: { idx in
                        currentIndex = idx
                        pagerBridge.jumpTo(index: idx, deferFullLoad: false)
                        recordCurrentViewed(index: idx)
                    }
                )
                .frame(height: 50)
            }

            HStack {
                if let entry = currentEntry {
                    let fav = store.isFavorite(entry)
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        store.toggleFavorite(entry)
                        showToast(fav ? "已移出收藏" : "已加入收藏")
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: fav ? "heart.fill" : "heart")
                                .font(.system(size: 21))
                                .foregroundStyle(fav ? Color.red : Color.white)
                            Text(fav ? "已收藏" : "收藏")
                                .font(.caption2)
                                .foregroundStyle(Color.white.opacity(0.9))
                        }
                        .frame(maxWidth: .infinity)
                    }

                    Button {
                        saveCurrentToPhotos()
                    } label: {
                        VStack(spacing: 4) {
                            if isSaving {
                                ProgressView()
                                    .tint(.white)
                                    .frame(height: 24)
                            } else {
                                Image(systemName: "square.and.arrow.down")
                                    .font(.system(size: 21))
                                    .foregroundStyle(Color.white)
                            }
                            Text(entry.isGIF ? "存 GIF" : "存原图")
                                .font(.caption2)
                                .foregroundStyle(Color.white.opacity(0.9))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .disabled(isSaving)

                    Button {
                        shareCurrentFile()
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 21))
                                .foregroundStyle(Color.white)
                            Text("分享")
                                .font(.caption2)
                                .foregroundStyle(Color.white.opacity(0.9))
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            .padding(.horizontal, 24)
        }
        .padding(.top, 14)
        .padding(.bottom, 12)
        .background(
            LinearGradient(
                colors: [.black.opacity(0.0), .black.opacity(0.68), .black.opacity(0.84)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
        )
    }

    private func recordCurrentViewed(index: Int) {
        guard items.indices.contains(index) else { return }
        let entry = items[index]
        store.recordViewed(
            entry: entry,
            folderPath: folderPathForProgress,
            itemIndex: folderPathForProgress != nil ? index : nil,
            totalItems: folderPathForProgress != nil ? items.count : nil
        )
    }

    private func ensureCurrentFileURL() async throws -> URL {
        guard let entry = currentEntry else { throw PhotoSaveError.fileMissing }
        if let ready = loadedFileURLs[currentIndex], FileManager.default.fileExists(atPath: ready.path) {
            return ready
        }
        if let cached = await MediaPipeline.shared.cachedFullImageURL(for: entry) {
            loadedFileURLs[currentIndex] = cached
            return cached
        }
        guard let server = store.server(for: entry.serverID) else {
            throw SMBServiceError.serverNotFound
        }
        let downloaded = try await MediaPipeline.shared.fullImageFileURL(for: entry, server: server)
        loadedFileURLs[currentIndex] = downloaded
        return downloaded
    }

    private func saveCurrentToPhotos() {
        guard let entry = currentEntry, !isSaving else { return }
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                let fileURL = try await ensureCurrentFileURL()
                try await PhotoLibrarySaver.saveFile(at: fileURL, originalFilename: entry.name)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                showToast(entry.isGIF ? "已无损保存 GIF 到系统相册" : "已保存原图到系统相册")
            } catch {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                showToast(error.localizedDescription)
            }
        }
    }

    private func shareCurrentFile() {
        Task {
            do {
                let url = try await ensureCurrentFileURL()
                shareFileURL = url
            } catch {
                showToast(error.localizedDescription)
            }
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            toastText = text
        }
        Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            if toastText == text {
                withAnimation(.easeInOut(duration: 0.2)) {
                    toastText = nil
                }
            }
        }
    }
}

// MARK: - Info Sheet

private struct PhotoInfoSheet: View {
    @Environment(\.dismiss) private var dismiss

    let entry: SMBEntry
    let cachedFileURL: URL?

    @State private var metadata: ImageFileMetadata?

    var body: some View {
        NavigationStack {
            List {
                Section("文件信息") {
                    infoRow("文件名", entry.name)
                    infoRow("共享路径", "/\(entry.share)/\(entry.path)")
                    infoRow("文件大小", Formatters.fileSize(entry.fileSize))
                    infoRow("格式", entry.fileExtension.uppercased())
                    infoRow("修改时间", Formatters.mediumDate.string(from: entry.modifiedAt))
                }

                if let metadata {
                    Section("图像与动图信息") {
                        infoRow("分辨率", metadata.resolutionText)
                        if metadata.frameCount > 1 {
                            infoRow("GIF 帧数", "\(metadata.frameCount) 帧")
                            if let duration = metadata.gifDuration {
                                infoRow("单次循环时长", String(format: "%.2f 秒", duration))
                            }
                        }
                        if let colorModel = metadata.colorModel {
                            infoRow("色彩空间", colorModel)
                        }
                    }

                    if metadata.cameraModel != nil || metadata.dateTaken != nil || metadata.lensInfo != nil {
                        Section("EXIF 拍摄参数") {
                            if let cam = metadata.cameraModel {
                                infoRow("设备", cam)
                            }
                            if let lens = metadata.lensInfo {
                                infoRow("参数", lens)
                            }
                            if let taken = metadata.dateTaken {
                                infoRow("拍摄时间", taken)
                            }
                        }
                    }
                }
            }
            .navigationTitle("图片详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                let targetURL: URL?
                if let cachedFileURL {
                    targetURL = cachedFileURL
                } else {
                    targetURL = await MediaPipeline.shared.cachedFullImageURL(for: entry)
                }
                if let url = targetURL {
                    metadata = await Task.detached(priority: .userInitiated) {
                        ImageDecoder.inspectMetadata(fileURL: url)
                    }.value
                }
            }
        }
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer(minLength: 16)
            Text(value)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}

// MARK: - Native Share Sheet Bridge

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
