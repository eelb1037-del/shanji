// 闪记跨端同步（macOS 端）：Keychain、配置、调度和设置界面。
//
// 安全边界：
// - Token 只存 Keychain（kSecClassGenericPassword），不进 UserDefaults、不进笔记目录
// - 服务器地址和开关存 UserDefaults（不是秘密）
// - 备份 ZIP 已排除 .shanji-sync.json（见 NoteStore.stageBackup）
//
// 调度：启动、切回前台、本地保存后防抖 2 秒、前台每 30 秒轻量拉一次、设置页手动。
// 失败指数退避（5s → 15s → 60s → 5min），只在设置页/状态栏温和提示，不弹模态框。

import Foundation
import Security
import SwiftUI

// MARK: - Keychain

enum Keychain {
    private static let service = "com.shanji.app.sync"
    private static let account = "server-token"

    static func readToken() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 存 Token。空字符串 = 删除
    static func saveToken(_ token: String) throws {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        guard !token.isEmpty else {
            let status = SecItemDelete(base as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.status(status) }
            return
        }
        var add = base
        add[kSecValueData as String] = Data(token.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let update: [String: Any] = [kSecValueData as String: Data(token.utf8)]
            let s2 = SecItemUpdate(base as CFDictionary, update as CFDictionary)
            guard s2 == errSecSuccess else { throw KeychainError.status(s2) }
        } else if status != errSecSuccess {
            throw KeychainError.status(status)
        }
    }

    enum KeychainError: Error, LocalizedError {
        case status(OSStatus)
        var errorDescription: String? {
            switch self {
            case .status(let s): return "Keychain 写入失败（\(s)）"
            }
        }
    }
}

// MARK: - 配置

struct SyncConfig: Equatable {
    var enabled: Bool
    var serverURL: String
    /// 方便界面显示；真正的 Token 在 Keychain 里
    static func load(_ defaults: UserDefaults) -> SyncConfig {
        SyncConfig(enabled: defaults.bool(forKey: "shanji.sync.enabled"),
                   serverURL: defaults.string(forKey: "shanji.sync.serverURL") ?? "")
    }
    func save(_ defaults: UserDefaults) {
        defaults.set(enabled, forKey: "shanji.sync.enabled")
        defaults.set(serverURL, forKey: "shanji.sync.serverURL")
    }
    var trimmedURL: String { serverURL.trimmingCharacters(in: .whitespacesAndNewlines) }
    var url: URL? {
        let s = trimmedURL
        guard !s.isEmpty else { return nil }
        // 允许不写协议：默认 https
        let fixed = s.contains("://") ? s : "https://" + s
        guard let u = URL(string: fixed), let scheme = u.scheme, scheme == "https" || scheme == "http" else { return nil }
        guard u.host != nil else { return nil }
        return u
    }
}

// MARK: - 调度

/// 持有协调器、按触发时机跑同步。ContentView 持有它
@MainActor
final class SyncController: ObservableObject {
    @Published private(set) var lastSummary: String = ""
    @Published private(set) var lastError: String?
    @Published private(set) var syncing = false
    @Published var config: SyncConfig {
        didSet { config.save(defaults) }
    }
    let store: NoteStore
    private let defaults: UserDefaults
    /// 当前协调器。只在 reconfigure() 里重建；读是开的（测试诊断、目录切换检查）
    private(set) var coordinator: SyncCoordinator?
    private var debounceTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var failures = 0
    /// 测试注入：不用真 Keychain
    var tokenProvider: () -> String? = { Keychain.readToken() }
    /// 测试注入：拦下客户端的网络请求（和 SyncClient.interceptor 同一形状）
    var interceptor: ((URLRequest) -> (Int, Data))?

    init(store: NoteStore, defaults: UserDefaults) {
        self.store = store
        self.defaults = defaults
        self.config = SyncConfig.load(defaults)
    }

    var isEnabled: Bool { config.enabled && config.url != nil && (tokenProvider() ?? "").count == 64 }

    /// 配置变了（设置页保存、笔记目录切换后调用）：重建协调器、立刻同步一次
    func reconfigure() {
        coordinator = nil
        failures = 0
        lastAttempt = nil
        guard isEnabled else { stop(); lastSummary = ""; return }
        let url = config.url!
        let client = SyncClient(baseURL: url, token: tokenProvider()!)
        client.interceptor = interceptor
        let deviceId = defaults.string(forKey: "shanji.sync.deviceId") ?? {
            let id = UUID().uuidString
            defaults.set(id, forKey: "shanji.sync.deviceId")
            return id
        }()
        do {
            let c = try SyncCoordinator(store: store, client: client,
                                        stateURL: store.syncFolder.appendingPathComponent(".shanji-sync.json"), deviceId: deviceId)
            coordinator = c
        } catch {
            lastError = "同步状态文件读不出来：\(error.localizedDescription)"
            return
        }
        start()
        Task { @MainActor in await self.syncNow() }
    }

    func start() {
        stopPolling()
        guard isEnabled else { return }
        // 前台每 30 秒轻量拉一次
        let interval = pollInterval
        pollTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard self.config.enabled else { return }
                await self.syncNow()
            }
        }
    }

    /// 轮询间隔（纳秒）。测试注入
    var pollInterval: UInt64 = 30_000_000_000
    /// 轮询是否在跑（切回前台后要能恢复）
    var isPolling: Bool { pollTask != nil }

    func stop() {
        stopPolling()
        debounceTask?.cancel(); debounceTask = nil
    }

    private func stopPolling() {
        pollTask?.cancel(); pollTask = nil
    }

    /// 本地保存/删除/置顶后调用：防抖 2 秒再推
    func scheduleSync() {
        guard isEnabled else { return }
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled else { return }
            await self.syncNow()
        }
    }

    /// 切回前台 / 手动 / 防抖 / 轮询。force 跳过失败退避：手动点和切回前台不能被静默吞掉
    func syncNow(force: Bool = false) async {
        guard isEnabled else { return }
        // 笔记目录被切换过：协调器还抱着旧目录的状态文件，照它跑会把旧目录的笔记全推成墓碑。先重建
        if let c = coordinator, c.folder != store.syncFolder.standardizedFileURL {
            reconfigure()
            return
        }
        guard let c = coordinator else { return }
        if syncing { return }
        syncing = true
        defer { syncing = false }
        let backoff = [5.0, 15.0, 60.0, 300.0][min(failures, 3)]
        if !force, failures > 0, let last = lastAttempt, Date().timeIntervalSince(last) < backoff {
            // 退避：上一轮失败后等一会儿再试。调用方不阻塞——这里只跳过本轮，由下一次触发再来
            return
        }
        lastAttempt = Date()
        let r = await c.runOnce()
        if r.ok {
            failures = 0
            lastError = nil
            lastSummary = r.summary
            // saveStatus 是 @Published，自赋值也会触发 ContentView 的 onReceive → scheduleSync，
            // 每两秒空转一轮。只在真的变了时才写
            let text = r.summary == "已是最新" ? store.saveStatus : "已同步 · \(r.summary) \(clockString(Date()))"
            if store.saveStatus != text { store.saveStatus = text }
        } else {
            failures += 1
            lastError = r.error
        }
    }

    private var lastAttempt: Date?

    /// 设置页「测试连接」
    func testConnection(url: String, token: String) async -> String {
        guard let u = SyncConfig(enabled: true, serverURL: url).url else { return "服务器地址格式不对" }
        guard token.count == 64 else { return "Token 应该是 64 位十六进制（openssl rand -hex 32）" }
        let client = SyncClient(baseURL: u, token: token.lowercased())
        return await client.testConnection()
    }

    /// 保存设置页填的值。Token 写 Keychain；返回错误文案（nil = 成功）
    func applySettings(enabled: Bool, serverURL: String, token: String) -> String? {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if enabled {
            guard SyncConfig(enabled: true, serverURL: serverURL).url != nil else { return "服务器地址格式不对" }
            guard trimmedToken.isEmpty || trimmedToken.count == 64 else { return "Token 应该是 64 位十六进制" }
        }
        do {
            if !trimmedToken.isEmpty { try Keychain.saveToken(trimmedToken) }
        } catch {
            return error.localizedDescription
        }
        config = SyncConfig(enabled: enabled, serverURL: serverURL)
        reconfigure()
        return nil
    }
}

// MARK: - 设置界面

struct SyncSettingsSection: View {
    @ObservedObject var controller: SyncController
    @State private var draftURL: String
    @State private var draftToken: String = ""
    @State private var draftEnabled: Bool
    @State private var message: String?
    @State private var testing = false

    init(controller: SyncController) {
        self.controller = controller
        _draftURL = State(initialValue: controller.config.serverURL)
        _draftEnabled = State(initialValue: controller.config.enabled)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("服务器同步").font(.system(size: 12, weight: .semibold))
            HStack {
                Toggle("启用", isOn: $draftEnabled).font(.system(size: 12))
                Spacer()
                if controller.syncing { ProgressView().controlSize(.small) }
                if !controller.lastSummary.isEmpty {
                    Text(controller.lastSummary).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            HStack {
                Text("服务器").font(.system(size: 12)).frame(width: 56, alignment: .leading)
                TextField("https://47.103.30.185:8446", text: $draftURL)
                    .textFieldStyle(.roundedBorder).font(.system(size: 12))
            }
            HStack {
                Text("Token").font(.system(size: 12)).frame(width: 56, alignment: .leading)
                SecureField(controller.tokenProvider() == nil ? "openssl rand -hex 32 生成的 64 位" : "已保存（留空保持不变）", text: $draftToken)
                    .textFieldStyle(.roundedBorder).font(.system(size: 12))
            }
            HStack {
                Button("测试连接") { Task { await test() } }
                    .controlSize(.small).disabled(testing || controller.syncing)
                Button("立即同步") { Task { await controller.syncNow(force: true) } }
                    .controlSize(.small).disabled(!controller.isEnabled || controller.syncing)
                Button("保存") { save() }
                    .controlSize(.small).disabled(!draftEnabled && draftURL.isEmpty && draftToken.isEmpty)
                Spacer()
                if let message {
                    Text(message).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            if let err = controller.lastError {
                Text(err).font(.system(size: 11)).foregroundStyle(.red).lineLimit(2)
            }
            Text("笔记正文会以明文存在服务器上（走 HTTPS）。密码、私钥这类东西不要记进闪记。Token 只存在这台 Mac 的钥匙串里。")
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    private func test() async {
        testing = true
        defer { testing = false }
        let token = draftToken.isEmpty ? (controller.tokenProvider() ?? "") : draftToken
        message = await controller.testConnection(url: draftURL, token: token)
    }

    private func save() {
        message = controller.applySettings(enabled: draftEnabled, serverURL: draftURL, token: draftToken)
        if message == nil { message = "已保存"; draftToken = "" }
    }
}
