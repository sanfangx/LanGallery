import SwiftUI

struct ServerEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: AppStore
    @StateObject private var bonjour = BonjourSMBBrowser()

    let editingServer: SMBServer?

    @State private var name = ""
    @State private var host = ""
    @State private var portText = "445"
    @State private var isGuest = false
    @State private var username = ""
    @State private var password = ""
    @State private var showPassword = false
    @State private var domain = ""
    @State private var defaultShare = ""
    @State private var defaultSubpath = ""

    @State private var isTesting = false
    @State private var discoveredShares: [SMBShareInfo] = []
    @State private var testStatusMessage: String?
    @State private var testErrorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                if editingServer == nil {
                    bonjourSection
                }

                Section("服务器信息") {
                    TextField("显示名称（如：书房电脑）", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("IP 地址或主机名（如：192.168.1.10）", text: $host)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    HStack {
                        Text("端口")
                        Spacer()
                        TextField("445", text: $portText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 80)
                    }
                }

                Section("身份认证") {
                    Toggle("访客（匿名）登录", isOn: $isGuest)

                    if !isGuest {
                        TextField("Windows / NAS 用户名", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        HStack {
                            if showPassword {
                                TextField("密码（本地加密保存）", text: $password)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                            } else {
                                SecureField("密码（本地加密保存）", text: $password)
                            }
                            Button {
                                showPassword.toggle()
                            } label: {
                                Image(systemName: showPassword ? "eye.slash" : "eye")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        TextField("工作组 / 域（可选，通常留空）", text: $domain)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Section {
                    Button {
                        Task { await testConnectionAndFetchShares() }
                    } label: {
                        HStack {
                            if isTesting {
                                ProgressView()
                                    .padding(.trailing, 6)
                                Text("正在连接并获取共享列表...")
                            } else {
                                Label("测试连接并获取共享目录", systemImage: "network")
                            }
                        }
                    }
                    .disabled(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isTesting)

                    if let status = testStatusMessage {
                        Label(status, systemImage: "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(.green)
                    }

                    if let error = testErrorMessage {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    if !discoveredShares.isEmpty {
                        Picker("固定默认共享", selection: $defaultShare) {
                            Text("每次手动选择").tag("")
                            ForEach(discoveredShares) { share in
                                Text(share.name).tag(share.name)
                            }
                        }
                    } else {
                        TextField("默认共享名（可选，留空进入共享列表）", text: $defaultShare)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    if !defaultShare.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        TextField("起始子文件夹（可选，如：壁纸/2025）", text: $defaultSubpath)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("快捷入口（可选）")
                } footer: {
                    Text("填写默认共享后，点击首页服务器会直接打开图库网格，省去一次点选。")
                }
            }
            .navigationTitle(editingServer == nil ? "添加 SMB 服务器" : "编辑服务器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        Task { await saveAndDismiss() }
                    }
                    .fontWeight(.semibold)
                    .disabled(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                populateInitialFields()
                if editingServer == nil {
                    bonjour.start()
                }
            }
            .onDisappear {
                bonjour.stop()
            }
        }
    }

    private var bonjourSection: some View {
        Section {
            if bonjour.hosts.isEmpty {
                HStack(spacing: 10) {
                    if bonjour.isSearching {
                        ProgressView()
                    }
                    Text(bonjour.isSearching ? "正在扫描局域网 SMB 设备..." : "未发现自动广播设备，可直接手动输入电脑 IP")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(bonjour.hosts) { item in
                    Button {
                        if name.isEmpty { name = item.name }
                        host = item.host
                        portText = "\(item.port)"
                    } label: {
                        HStack {
                            Image(systemName: "desktopcomputer")
                                .foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name)
                                    .foregroundStyle(.primary)
                                Text("\(item.host):\(item.port)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("填入")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.tint)
                        }
                    }
                }
            }
        } header: {
            HStack {
                Text("局域网发现")
                Spacer()
                Button(bonjour.isSearching ? "重扫" : "扫描") {
                    bonjour.start()
                }
                .font(.caption)
            }
        }
    }

    private func populateInitialFields() {
        guard let server = editingServer else { return }
        name = server.name
        host = server.host
        portText = "\(server.port)"
        isGuest = server.isGuest
        username = server.username
        password = KeychainStore.loadPassword(for: server.id)
        domain = server.domain
        defaultShare = server.defaultShare
        defaultSubpath = server.defaultSubpath
    }

    private func sanitizedHost(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.lowercased().hasPrefix("smb://") {
            cleaned = String(cleaned.dropFirst(6))
        }
        if let slashIdx = cleaned.firstIndex(of: "/") {
            cleaned = String(cleaned[..<slashIdx])
        }
        return cleaned
    }

    private func buildServerDraft() -> SMBServer {
        let port = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 445
        return SMBServer(
            id: editingServer?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            host: sanitizedHost(host),
            port: (1...65535).contains(port) ? port : 445,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            isGuest: isGuest,
            domain: domain.trimmingCharacters(in: .whitespacesAndNewlines),
            defaultShare: defaultShare.trimmingCharacters(in: .whitespacesAndNewlines),
            defaultSubpath: SMBPath.normalize(defaultSubpath),
            createdAt: editingServer?.createdAt ?? Date()
        )
    }

    private func testConnectionAndFetchShares() async {
        isTesting = true
        testStatusMessage = nil
        testErrorMessage = nil
        defer { isTesting = false }

        let draft = buildServerDraft()
        do {
            let shares = try await SMBService.shared.listShares(server: draft, passwordOverride: password)
            discoveredShares = shares
            testStatusMessage = shares.isEmpty
                ? "连接成功，但未枚举到可见共享文件夹（可手动输入共享名）。"
                : "连接成功！发现 \(shares.count) 个可用共享目录。"
            if defaultShare.isEmpty, shares.count == 1 {
                defaultShare = shares[0].name
            }
        } catch {
            // If IPC$ share enumeration is restricted but user specified a defaultShare, test direct share access
            if !draft.defaultShare.isEmpty {
                do {
                    let count = try await SMBService.shared.testShareDirect(
                        server: draft,
                        share: draft.defaultShare,
                        path: draft.defaultSubpath,
                        passwordOverride: password
                    )
                    testStatusMessage = "直连共享「\(draft.defaultShare)」成功！发现 \(count) 个条目。"
                    return
                } catch let directError {
                    testErrorMessage = "连接失败：\(directError.localizedDescription)"
                    return
                }
            }
            testErrorMessage = "连接失败：\(error.localizedDescription)"
        }
    }

    private func saveAndDismiss() async {
        let server = buildServerDraft()
        await store.saveServer(server, password: password)
        dismiss()
    }
}
