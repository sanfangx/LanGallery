import SwiftUI

enum LibraryRoute: Hashable {
    case shareList(SMBServer)
    case folder(server: SMBServer, share: String, path: String)
}

private struct OpenLibraryRouteKey: EnvironmentKey {
    static let defaultValue: (LibraryRoute) -> Void = { _ in }
}

extension EnvironmentValues {
    var openLibraryRoute: (LibraryRoute) -> Void {
        get { self[OpenLibraryRouteKey.self] }
        set { self[OpenLibraryRouteKey.self] = newValue }
    }
}

struct ServerListView: View {
    @EnvironmentObject private var store: AppStore
    @State private var navigationPath = NavigationPath()
    @State private var showingAddSheet = false
    @State private var editingServer: SMBServer?
    @State private var showingSettings = false

    var body: some View {
        NavigationStack(path: $navigationPath) {
            Group {
                if store.servers.isEmpty && store.hasLoaded {
                    emptyStateView
                } else {
                    serverList
                }
            }
            .navigationTitle("图库")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        showingSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("设置")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showingAddSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("添加 SMB 服务器")
                }
            }
            .navigationDestination(for: LibraryRoute.self) { route in
                switch route {
                case .shareList(let server):
                    ShareListView(server: server)
                case .folder(let server, let share, let path):
                    FolderBrowserView(
                        server: server,
                        share: share,
                        path: path
                    )
                }
            }
            .sheet(isPresented: $showingAddSheet) {
                ServerEditorSheet(editingServer: nil)
            }
            .sheet(item: $editingServer) { server in
                ServerEditorSheet(editingServer: server)
            }
            .sheet(isPresented: $showingSettings) {
                SettingsView()
            }
        }
        .environment(\.openLibraryRoute) { route in
            navigationPath.append(route)
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 18) {
            Image(systemName: "externaldrive.connected.to.line.below.fill")
                .font(.system(size: 58))
                .foregroundStyle(.tint)
                .padding(.bottom, 4)

            Text("还没有 SMB 图库源")
                .font(.title3.weight(.semibold))

            Text("在电脑上开启 Windows 文件共享，然后点击下方按钮添加电脑 IP 或自动扫描局域网设备，即可流畅浏览上万张图片与 GIF。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)

            Button {
                showingAddSheet = true
            } label: {
                Label("添加 SMB 服务器", systemImage: "plus.circle.fill")
                    .font(.headline)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
    }

    private var serverList: some View {
        List {
            Section {
                ForEach(store.servers) { server in
                    Button {
                        openServer(server)
                    } label: {
                        HStack(spacing: 14) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .fill(Color.accentColor.opacity(0.14))
                                    .frame(width: 44, height: 44)
                                Image(systemName: server.defaultShare.isEmpty ? "desktopcomputer" : "photo.stack.fill")
                                    .font(.system(size: 20, weight: .semibold))
                                    .foregroundStyle(.tint)
                            }

                            VStack(alignment: .leading, spacing: 3) {
                                Text(server.displayName)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.primary)

                                Text(server.connectionSummary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)

                                if !server.defaultSubpath.isEmpty {
                                    Text("/\(server.defaultSubpath)")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                }
                            }

                            Spacer()

                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 4)
                    }
                    .contextMenu {
                        Button {
                            navigationPath.append(LibraryRoute.shareList(server))
                        } label: {
                            Label("浏览全部共享目录", systemImage: "folder")
                        }
                        Button {
                            editingServer = server
                        } label: {
                            Label("编辑连接", systemImage: "pencil")
                        }
                        Divider()
                        Button(role: .destructive) {
                            Task { await store.deleteServer(server) }
                        } label: {
                            Label("删除服务器", systemImage: "trash")
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            Task { await store.deleteServer(server) }
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        Button {
                            editingServer = server
                        } label: {
                            Label("编辑", systemImage: "pencil")
                        }
                        .tint(.orange)
                    }
                }
            } header: {
                Text("局域网电脑 / NAS")
            } footer: {
                Text("长按或左滑服务器可编辑配置或切换共享目录。")
            }
        }
        .listStyle(.insetGrouped)
    }

    private func openServer(_ server: SMBServer) {
        if !server.defaultShare.isEmpty {
            navigationPath.append(
                LibraryRoute.folder(
                    server: server,
                    share: server.defaultShare,
                    path: server.defaultSubpath
                )
            )
        } else {
            navigationPath.append(LibraryRoute.shareList(server))
        }
    }
}
