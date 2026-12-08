import SwiftUI

struct ShareListView: View {
    let server: SMBServer

    @State private var shares: [SMBShareInfo] = []
    @State private var isLoading = true
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if isLoading && shares.isEmpty {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在连接 \(server.host)...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage, shares.isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 44))
                        .foregroundStyle(.orange)
                    Text("无法获取共享列表")
                        .font(.headline)
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    Button("重试") {
                        Task { await loadShares() }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if shares.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "folder.badge.questionmark")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                    Text("此电脑上没有公开的共享文件夹")
                        .font(.headline)
                    Text("请确认 Windows 文件夹已右键「属性 → 共享」开启共享权限。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(shares) { share in
                    NavigationLink(
                        value: LibraryRoute.folder(
                            server: server,
                            share: share.name,
                            path: "",
                            initialHighlightPath: nil
                        )
                    ) {
                        HStack(spacing: 14) {
                            Image(systemName: "folder.fill")
                                .font(.title2)
                                .foregroundStyle(.tint)
                                .frame(width: 34)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(share.name)
                                    .font(.body.weight(.medium))
                                if !share.comment.isEmpty {
                                    Text(share.comment)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                .listStyle(.insetGrouped)
                .refreshable {
                    await loadShares()
                }
            }
        }
        .navigationTitle(server.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await loadShares()
        }
    }

    private func loadShares() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            shares = try await SMBService.shared.listShares(server: server)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
