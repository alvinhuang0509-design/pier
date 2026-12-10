// Cowbell 菜单栏面板
//
// 单文件 AppKit + SwiftUI，由 bin/build-menubar.sh 用 swiftc 直接编译（无需 Xcode 工程）。
//
//   状态圆点  —— NSStatusItem 常驻，15s 轮询 /healthz，颜色表示 未响应/凭据异常/即将到期/正常
//   面板      —— NSPopover + NSHostingView，简洁风格：单一强调色、低饱和卡片、等宽数字
//   数据      —— /healthz（免鉴权）+ /admin/stats（Bearer，读 ~/.config/cowbell/api-key）
//
// 路径与服务端、launch.sh、install-daemon.sh 保持一致；改这里要同步改那三处。

import AppKit
import SwiftUI

// MARK: - 路径与常量

let bridgeURL = ProcessInfo.processInfo.environment["COWELL_URL"] ?? "http://127.0.0.1:8642"
let confDir = NSHomeDirectory() + "/.config/cowbell"
let apiKeyPath = confDir + "/api-key"
let label = "com.hu.cowbell"
let logPath = "/tmp/cowbell.out.log"
let errLogPath = "/tmp/cowbell.err.log"

// MARK: - 数据模型

struct Health: Equatable {
    var reachable = false
    var ok = false
    var source = "—"
    var expiresAtMs: Double = 0

    var expiresInDays: Double? {
        guard expiresAtMs > 0 else { return nil }
        return (expiresAtMs - Date().timeIntervalSince1970 * 1000) / 86_400_000
    }
}

struct RequestEntry: Decodable {
    let at: Double
    let model: String
    let stream: Bool?
    let status: Int
    let ms: Double
    let error: String?

    var failed: Bool { status >= 400 }
    var date: Date { Date(timeIntervalSince1970: at / 1000) }
}

struct BridgeStats: Decodable {
    struct Requests: Decodable {
        let total: Int
        let errors: Int
        let pending: Int
    }
    struct Rate: Decodable {
        let concurrency: Int
        let min_interval_ms: Int
    }
    struct Credential: Decodable {
        let source: String?
        let expires_at: Double?
        let ok: Bool?
    }

    let started_at: Double
    let uptime_ms: Double
    let requests: Requests
    let recent: [RequestEntry]
    let rate: Rate
    let default_model: String
    let api_key: String
    let credential: Credential
}

// MARK: - 模型（视图状态 + 全部动作）

final class BridgeModel: ObservableObject {
    @Published var health = Health()
    @Published var stats: BridgeStats?
    @Published var keyMask = "—"
    @Published var keyExists = false
    @Published var notice: String?

    /// 圆点颜色由健康状态驱动；AppDelegate 注册回调。
    var onHealthChange: ((Health) -> Void)?

    // ---------------------------------------------------------- 数据刷新

    func refresh(refreshStats: Bool) {
        fetchHealth()
        refreshKeyInfo()
        if refreshStats { fetchStats() }
    }

    private func fetchHealth() {
        guard let url = URL(string: bridgeURL + "/healthz") else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 3
        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            var h = Health()
            if let http = response as? HTTPURLResponse, http.statusCode == 200,
               let data, let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                h.reachable = true
                h.ok = (obj["status"] as? String) == "ok"
                if let cred = obj["credential"] as? [String: Any] {
                    h.source = (cred["source"] as? String) ?? "未知"
                    h.expiresAtMs = (cred["expires_at"] as? NSNumber)?.doubleValue ?? 0
                    if let ok = cred["ok"] as? Bool { h.ok = h.ok && ok }
                }
                if h.source.isEmpty { h.source = "未知"; h.ok = false }
            }
            DispatchQueue.main.async {
                self?.health = h
                self?.onHealthChange?(h)
            }
        }.resume()
    }

    private func fetchStats() {
        guard let key = readAPIKey(), let url = URL(string: bridgeURL + "/admin/stats") else {
            stats = nil
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 3
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            guard let data, let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let decoded = try? JSONDecoder().decode(BridgeStats.self, from: data) else {
                DispatchQueue.main.async { self?.stats = nil }
                return
            }
            DispatchQueue.main.async { self?.stats = decoded }
        }.resume()
    }

    private func refreshKeyInfo() {
        if let key = readAPIKey() {
            keyExists = true
            keyMask = mask(key)
        } else {
            keyExists = false
            keyMask = "未找到 api-key 文件"
        }
    }

    // ---------------------------------------------------------- 动作

    func copyBaseURL() {
        setPasteboard(bridgeURL + "/v1", notice: "Base URL 已复制")
    }

    func copyAPIKey() {
        guard let key = readAPIKey() else {
            flash("未找到 \(apiKeyPath)")
            return
        }
        setPasteboard(key, notice: "API Key 已复制")
    }

    func copyFullConfig() {
        var lines = [
            "Base URL: \(bridgeURL)/v1",
            "Model:    chat-pro / chat-lite / chat-nano",
        ]
        if let key = readAPIKey() { lines.append("API Key:  \(key)") }
        setPasteboard(lines.joined(separator: "\n"), notice: "接入配置已复制")
    }

    /// 重置前的确认框。放在 AppKit 侧，避免 SwiftUI 的 @State 宏依赖。
    func requestReset() {
        let alert = NSAlert()
        alert.messageText = "重新生成本机 API Key？"
        alert.informativeText = "会写入新的随机密钥并重启本地服务。用旧密钥配置的客户端需要更新；不会改动 TeleAgent 账号凭据。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "重新生成")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { resetAPIKey() }
    }

    /// 重新生成本机密钥并重启服务。只改本地文件，不触碰账号凭据。
    func resetAPIKey() {
        let key = randomHex(24)
        do {
            try writeSecret(key)
        } catch {
            flash("写入失败：\(error.localizedDescription)")
            return
        }
        refreshKeyInfo()
        restartService()
        flash("已生成新密钥并重启服务")
    }

    func restartService() {
        kickstart()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.refresh(refreshStats: true)
        }
    }

    func openLogs() {
        let path = logPath
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: NSTemporaryDirectory()))
        }
        flash("已打开日志")
    }

    func openConfDir() {
        NSWorkspace.shared.open(URL(fileURLWithPath: confDir))
    }

    func quit() {
        NSApp.terminate(nil)
    }

    // ---------------------------------------------------------- 工具

    func flash(_ text: String) {
        notice = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            if self?.notice == text { self?.notice = nil }
        }
    }

    private func setPasteboard(_ text: String, notice: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        flash(notice)
    }

    private func kickstart() {
        let process = Process()
        process.launchPath = "/bin/launchctl"
        process.arguments = ["kickstart", "-k", "gui/\(getuid())/\(label)"]
        do { try process.run() } catch { flash("重启失败：\(error.localizedDescription)") }
    }

    private func mask(_ key: String) -> String {
        guard key.count > 12 else { return "已设置" }
        return "\(key.prefix(6))…\(key.suffix(4))"
    }

    private func randomHex(_ bytes: Int) -> String {
        var buffer = [UInt8](repeating: 0, count: bytes)
        for index in buffer.indices {
            buffer[index] = UInt8.random(in: 0...255)
        }
        return buffer.map { String(format: "%02x", $0) }.joined()
    }

    private func writeSecret(_ value: String) throws {
        let url = URL(fileURLWithPath: apiKeyPath)
        try value.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

// MARK: - 设计令牌
//
// 简洁风格的四条约束：
//   1. 只有一个强调色（accent），其余是中性灰与三种语义色；
//   2. 只用三档字号（13 标题 / 12 正文 / 10-11 标注）+ 等宽数字；
//   3. 间距 4 / 8 / 12 / 16 四档，圆角 10 / 6 两档；
//   4. 卡片靠 4% 前景色填充区分层次，不用描边、不用渐变、不用阴影。

enum Tok {
    enum Sp {
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
    }

    enum R {
        static let card: CGFloat = 10
        static let control: CGFloat = 6
    }

    enum F {
        static let title = Font.system(size: 13, weight: .semibold)
        static let body = Font.system(size: 12)
        static let caption = Font.system(size: 10)
        static let mono = Font.system(size: 11, design: .monospaced)
        static let monoSmall = Font.system(size: 10, design: .monospaced)
    }
}

enum Tone {
    case ok, warn, danger, accent, muted

    var color: Color {
        switch self {
        case .ok: return .green
        case .warn: return .orange
        case .danger: return .red
        case .accent: return .accentColor
        case .muted: return .secondary
        }
    }
}

// MARK: - 通用组件

struct Card<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tok.Sp.s) {
            Text(title)
                .font(Tok.F.caption)
                .foregroundStyle(.secondary)
            content
        }
        .padding(Tok.Sp.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Tok.R.card, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }
}

struct KeyValueRow: View {
    let label: String
    let value: String
    var mono = false
    var tone: Tone?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tok.Sp.s) {
            Text(label)
                .font(Tok.F.body)
                .foregroundStyle(.secondary)
            Spacer(minLength: Tok.Sp.s)
            Text(value)
                .font(mono ? Tok.F.mono : Tok.F.body)
                .foregroundStyle(tone?.color ?? .primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }
}

struct Pill: View {
    let text: String
    let tone: Tone

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(tone.color)
                .frame(width: 6, height: 6)
            Text(text)
                .font(Tok.F.caption)
                .foregroundStyle(tone.color)
        }
        .padding(.horizontal, Tok.Sp.s)
        .padding(.vertical, 3)
        .background(Capsule().fill(tone.color.opacity(0.12)))
    }
}

struct MiniButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Tok.F.body)
            .foregroundStyle(Color.primary)
            .padding(.horizontal, Tok.Sp.s + 2)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: Tok.R.control, style: .continuous)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.12 : 0.06))
            )
    }
}

// MARK: - 面板

struct PanelView: View {
    @ObservedObject var model: BridgeModel

    private struct ModelInfo {
        let id: String
        let name: String
    }

    private static let models = [
        ModelInfo(id: "chat-pro", name: "旗舰"),
        ModelInfo(id: "chat-lite", name: "智能"),
        ModelInfo(id: "chat-nano", name: "轻量"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.35)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: Tok.Sp.s + 2) {
                    serviceCard
                    credentialCard
                    modelsCard
                    keyCard
                    recentCard
                }
                .padding(Tok.Sp.m)
            }
            Divider().opacity(0.35)
            footer
        }
        .frame(width: 320, height: 660)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // ---------------------------------------------------------- 头部

    private var statusText: String {
        if !model.health.reachable { return "未响应" }
        return model.health.ok ? "运行中" : "凭据异常"
    }

    private var statusTone: Tone {
        if !model.health.reachable { return .danger }
        return model.health.ok ? .ok : .warn
    }

    private var header: some View {
        HStack(spacing: Tok.Sp.s) {
            Text("Cowbell")
                .font(Tok.F.title)
            if let notice = model.notice {
                Text(notice)
                    .font(Tok.F.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Tok.Sp.s)
            Pill(text: statusText, tone: statusTone)
        }
        .padding(.horizontal, Tok.Sp.l)
        .padding(.vertical, Tok.Sp.m - 2)
    }

    // ---------------------------------------------------------- 卡片

    private var serviceCard: some View {
        Card("服务") {
            VStack(spacing: Tok.Sp.s) {
                HStack(spacing: Tok.Sp.s) {
                    Text("Base URL")
                        .font(Tok.F.body)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: Tok.Sp.s)
                    Text(bridgeURL + "/v1")
                        .font(Tok.F.mono)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    iconButton("doc.on.doc") { model.copyBaseURL() }
                }
                KeyValueRow(label: "端口", value: portText, mono: true)
                KeyValueRow(label: "限流", value: rateText)
                KeyValueRow(label: "队列", value: queueText)
                KeyValueRow(label: "运行时长", value: uptimeText)
            }
        }
    }

    private var credentialCard: some View {
        Card("凭据") {
            VStack(spacing: Tok.Sp.s) {
                KeyValueRow(label: "来源", value: model.health.reachable ? model.health.source : "—", mono: true)
                KeyValueRow(label: "到期", value: expiryText, tone: expiryTone)
            }
        }
    }

    private var modelsCard: some View {
        Card("模型") {
            VStack(spacing: Tok.Sp.s) {
                ForEach(Self.models, id: \.id) { item in
                    HStack(spacing: Tok.Sp.s) {
                        Text(item.name)
                            .font(Tok.F.body)
                        Text(item.id)
                            .font(Tok.F.mono)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: Tok.Sp.s)
                        if item.id == defaultModel {
                            Pill(text: "默认", tone: .accent)
                        }
                    }
                }
                KeyValueRow(label: "上下文", value: "100K 窗口 · 16K 输出")
            }
        }
    }

    private var keyCard: some View {
        Card("本机 API Key") {
            VStack(spacing: Tok.Sp.s) {
                HStack(spacing: Tok.Sp.s) {
                    Text(model.keyMask)
                        .font(Tok.F.mono)
                        .foregroundStyle(model.keyExists ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: Tok.Sp.s)
                    iconButton("doc.on.doc") { model.copyAPIKey() }
                }
                HStack(spacing: Tok.Sp.s) {
                    Button("复制") { model.copyAPIKey() }
                        .buttonStyle(MiniButtonStyle())
                    Button("重新生成") { model.requestReset() }
                        .buttonStyle(MiniButtonStyle())
                    Spacer(minLength: Tok.Sp.s)
                    Button("复制配置") { model.copyFullConfig() }
                        .buttonStyle(MiniButtonStyle())
                }
            }
        }
    }

    private var recentCard: some View {
        Card("最近请求") {
            if let stats = model.stats, !stats.recent.isEmpty {
                VStack(spacing: Tok.Sp.xs) {
                    ForEach(Array(stats.recent.prefix(4).enumerated()), id: \.offset) { _, entry in
                        HStack(spacing: Tok.Sp.s) {
                            Text(timeText(entry.date))
                                .font(Tok.F.monoSmall)
                                .foregroundStyle(.secondary)
                            Text(entry.model)
                                .font(Tok.F.monoSmall)
                            Spacer(minLength: Tok.Sp.xs)
                            Text("\(entry.status)")
                                .font(Tok.F.monoSmall)
                                .foregroundStyle(entry.failed ? Tone.danger.color : .secondary)
                            Text("\(Int(entry.ms))ms")
                                .font(Tok.F.monoSmall)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let stats = model.stats, stats.requests.errors > 0 {
                        HStack {
                            Text("失败 \(stats.requests.errors) / 共 \(stats.requests.total)")
                                .font(Tok.F.caption)
                                .foregroundStyle(Tone.danger.color)
                            Spacer()
                        }
                    }
                }
            } else {
                Text(model.stats == nil ? "读取中…" : "暂无请求（自上次重启起）")
                    .font(Tok.F.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // ---------------------------------------------------------- 底部

    private var footer: some View {
        HStack(spacing: Tok.Sp.m) {
            footButton("日志") { model.openLogs() }
            footButton("配置") { model.openConfDir() }
            footButton("重启") { model.restartService() }
            Spacer(minLength: Tok.Sp.s)
            footButton("退出") { model.quit() }
        }
        .padding(.horizontal, Tok.Sp.l)
        .padding(.vertical, Tok.Sp.s + 1)
    }

    // ---------------------------------------------------------- 派生文本

    private var portText: String {
        String(URL(string: bridgeURL)?.port ?? 8642)
    }

    private var defaultModel: String {
        model.stats?.default_model ?? "chat-pro"
    }

    private var rateText: String {
        guard let stats = model.stats else { return "串行 · ≥1500ms" }
        return "串行 · ≥\(stats.rate.min_interval_ms)ms"
    }

    private var queueText: String {
        guard let stats = model.stats else { return "—" }
        return stats.requests.pending == 0 ? "空闲" : "\(stats.requests.pending) 个等待"
    }

    private var uptimeText: String {
        guard let stats = model.stats else { return "—" }
        let seconds = Int(stats.uptime_ms / 1000)
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3_600
        let minutes = (seconds % 3_600) / 60
        if days > 0 { return "\(days) 天 \(String(format: "%02d:%02d", hours, minutes))" }
        if hours > 0 { return "\(hours) 小时 \(minutes) 分" }
        return "\(minutes) 分钟"
    }

    private var expiryText: String {
        guard let days = model.health.expiresInDays else { return "—" }
        let date = Date(timeIntervalSince1970: model.health.expiresAtMs / 1000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-M-d HH:mm"
        return "\(formatter.string(from: date)) · 剩余 \(String(format: "%.1f", days)) 天"
    }

    private var expiryTone: Tone? {
        guard let days = model.health.expiresInDays else { return nil }
        if days < 0 { return .danger }
        if days < 3 { return .warn }
        return nil
    }

    private func timeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }

    // ---------------------------------------------------------- 小组件

    private func iconButton(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .medium))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help("复制")
    }

    private func footButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(Tok.F.caption)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - AppKit 外壳

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private let model = BridgeModel()
    private var timer: Timer?
    private var panel: NSHostingController<PanelView>!

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = Self.dotImage(color: .systemGray)
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(togglePanel)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        model.onHealthChange = { [weak self] health in
            self?.statusItem.button?.image = Self.dotImage(color: Self.dotColor(health))
        }

        panel = NSHostingController(rootView: PanelView(model: model))
        popover.contentViewController = panel
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentSize = NSSize(width: 320, height: 660)

        model.refresh(refreshStats: false)

        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.model.refresh(refreshStats: self.popover.isShown)
        }

        // 开发辅助：以 COWBELL_OPEN_PANEL=1 启动时自动展开面板，便于截图核对。
        if ProcessInfo.processInfo.environment["COWBELL_OPEN_PANEL"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.showPanel()
            }
        }

        // 开发辅助：COWBELL_SNAPSHOT=<png 路径> 时把面板自身渲染成 PNG 后退出，
        // 用于不依赖录屏权限的视觉核对。
        if let path = ProcessInfo.processInfo.environment["COWBELL_SNAPSHOT"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.showPanel()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                    self?.writeSnapshot(to: path)
                    NSApp.terminate(nil)
                }
            }
        }
    }

    private func writeSnapshot(to path: String) {
        guard let view = panel?.view else { return }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
    }

    @objc private func togglePanel() {
        if NSApp.currentEvent?.type == .rightMouseDown {
            showContextMenu()
            return
        }
        if popover.isShown {
            closePanel()
        } else {
            showPanel()
        }
    }

    @objc private func showPanel() {
        guard let button = statusItem.button else { return }
        model.refresh(refreshStats: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        button.highlight(true)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func closePanel() {
        popover.performClose(nil)
        statusItem.button?.highlight(false)
    }

    private func showContextMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "打开面板", action: #selector(showPanel), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "复制 Base URL", action: #selector(copyBaseURL), keyEquivalent: "").target = self
        menu.addItem(withTitle: "退出 Cowbell", action: #selector(quit), keyEquivalent: "q").target = self
        if let button = statusItem.button {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
        }
    }

    @objc private func copyBaseURL() {
        model.copyBaseURL()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    func popoverDidClose(_ notification: Notification) {
        statusItem.button?.highlight(false)
    }

    // ---------------------------------------------------------- 圆点

    static func dotColor(_ health: Health) -> NSColor {
        if !health.reachable { return .systemRed }
        if !health.ok { return .systemOrange }
        if let days = health.expiresInDays, days < 3 { return .systemYellow }
        return .systemGreen
    }

    static func dotImage(color: NSColor) -> NSImage {
        let size = NSSize(width: 12, height: 12)
        let image = NSImage(size: size)
        image.lockFocus()
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: 2.5, y: 2.5, width: 7, height: 7)).fill()
        image.unlockFocus()
        image.isTemplate = false
        return image
    }
}

// MARK: - 文件读取

func readAPIKey() -> String? {
    guard let text = try? String(contentsOfFile: apiKeyPath, encoding: .utf8) else { return nil }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

// MARK: - 入口

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
