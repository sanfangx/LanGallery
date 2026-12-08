import SwiftUI

@main
struct LanGalleryApp: App {
    @StateObject private var store = AppStore.shared
    @ObservedObject private var settings = AppSettings.shared

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(store)
                .task {
                    await SMBService.shared.updateMaxConnections(settings.smbMaxConnections)
                    await MediaPipeline.shared.updateSettings(
                        thumbnailLimitMB: settings.thumbnailCacheLimitMB,
                        fullImageLimitMB: settings.fullImageCacheLimitMB,
                        thumbnailResolution: settings.thumbnailResolution
                    )
                    await store.loadInitialData()
                }
        }
    }
}

private struct RootTabView: View {
    var body: some View {
        TabView {
            ServerListView()
                .tabItem {
                    Label("图库", systemImage: "photo.on.rectangle.angled")
                }

            FavoritesView()
                .tabItem {
                    Label("收藏", systemImage: "heart.fill")
                }

            HistoryView()
                .tabItem {
                    Label("历史", systemImage: "clock.arrow.circlepath")
                }
        }
    }
}
