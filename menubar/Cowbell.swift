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

// MARK: - 引导流程（首次启动）

/// 引导页面的四个阶段：空态 → 扫描 → 结果 → 暴露配置
enum OnboardStage: String {
    case empty, scanning, results, config
}

/// 本机扫描到的一个智能体。扫描只做只读探测（应用包 / 配置目录是否存在），不联网、不读密钥。
struct AgentFinding: Identifiable, Equatable {
    let id: String
    let name: String
    let detail: String
    let symbol: String
    let present: Bool
    /// 已登录状态，只在能可靠判断时给出（TeleAgent 看凭据文件是否存在）
    let login: String?
    /// 只有 TeleAgent 能走完 P3 暴露配置，其余行仅作信息展示
    let bridged: Bool

    var pillText: String { login ?? "已安装" }
    var pillTone: Tone {
        switch login {
        case "已登录": return .ok
        case "未登录": return .warn
        default: return .muted
        }
    }
}

/// 一个探测项：多条路径任一存在即视为已安装
struct AgentProbe {
    let id: String
    let name: String
    let symbol: String
    let paths: [String]
    let caption: String
    let bridged: Bool
    /// 判断登录态用的只读标记文件；不解析内容
    let loginMarker: String?

    func detect() -> AgentFinding? {
        let fm = FileManager.default
        guard let hit = paths.first(where: { fm.fileExists(atPath: $0) }) else { return nil }
        var login: String? = nil
        if let marker = loginMarker {
            login = fm.fileExists(atPath: marker) ? "已登录" : "未登录"
        }
        return AgentFinding(id: id, name: name, detail: hit, symbol: symbol,
                            present: true, login: login, bridged: bridged)
    }
}

enum AgentCatalog {
    static let home = NSHomeDirectory()

    /// 只列真实会装在本机的智能体；顺序即扫描顺序，TeleAgent 放最前。
    static let probes: [AgentProbe] = [
        AgentProbe(id: "teleagent", name: "TeleAgent", symbol: "bolt.horizontal.circle",
                   paths: ["/Applications/TeleAgent.app", home + "/Applications/TeleAgent.app"],
                   caption: "正在检查 TeleAgent…",
                   bridged: true, loginMarker: home + "/.dsh/.credentials.yaml"),
        AgentProbe(id: "claude-code", name: "Claude Code", symbol: "terminal",
                   paths: [home + "/.claude"],
                   caption: "正在检查命令行智能体…",
                   bridged: false, loginMarker: nil),
        AgentProbe(id: "codex", name: "Codex CLI", symbol: "terminal",
                   paths: [home + "/.codex"],
                   caption: "正在检查命令行智能体…",
                   bridged: false, loginMarker: nil),
        AgentProbe(id: "claude", name: "Claude", symbol: "sparkles",
                   paths: ["/Applications/Claude.app"],
                   caption: "正在检查客户端应用…",
                   bridged: false, loginMarker: nil),
        AgentProbe(id: "chatgpt", name: "ChatGPT", symbol: "bubble.left.and.bubble.right",
                   paths: ["/Applications/ChatGPT.app"],
                   caption: "正在检查客户端应用…",
                   bridged: false, loginMarker: nil),
        AgentProbe(id: "cursor", name: "Cursor", symbol: "cursorarrow.rays",
                   paths: ["/Applications/Cursor.app"],
                   caption: "正在检查编辑器…",
                   bridged: false, loginMarker: nil),
        AgentProbe(id: "vscode", name: "VS Code", symbol: "chevron.left.forwardslash.chevron.right",
                   paths: ["/Applications/Visual Studio Code.app"],
                   caption: "正在检查编辑器…",
                   bridged: false, loginMarker: nil),
        AgentProbe(id: "gemini", name: "Gemini CLI", symbol: "terminal",
                   paths: [home + "/.gemini"],
                   caption: "正在检查命令行智能体…",
                   bridged: false, loginMarker: nil),
    ]

    /// 未安装但值得提示的对照项（灰行，不可选）
    static var suggestions: [AgentProbe] { probes.filter { !$0.bridged } }
}

// MARK: - 模型（视图状态 + 全部动作）

final class BridgeModel: ObservableObject {
    @Published var health = Health()
    @Published var stats: BridgeStats?
    @Published var keyMask = "—"
    @Published var keyExists = false
    @Published var notice: String?
    /// 窗口应用当前选中的侧边栏页面
    @Published var page = Page.overview

    // ---------------------------------------------------------- 智能体页探测

    /// 就绪态「智能体」页的探测结果。和引导扫描用的是同一套只读探测，
    /// 但状态独立存放，避免打开页面就把引导流程的状态搅乱。
    @Published var agentFindings: [AgentFinding] = []
    @Published var agentScanning = false
    @Published var agentScanned = false

    // ---------------------------------------------------------- 引导流程状态

    @Published var onboarding = false
    @Published var onStage = OnboardStage.empty
    @Published var findings: [AgentFinding] = []
    @Published var scanning = false
    @Published var scanFailed = false
    @Published var scanErrorText = ""
    @Published var scanCaption = ""
    @Published var selectedAgentID: String?
    @Published var keyRevealed = false
    @Published var copiedTag: String?
    @Published var finishing = false
    @Published var finishError: String?
    @Published var showExample = false
    @Published var manualMode = false

    /// 窗口壳需要跟着引导态切换尺寸：SwiftUI 这边只报告状态，尺寸由 AppDelegate 处理。
    var onModeChange: (() -> Void)?

    /// 圆点颜色由健康状态驱动；AppDelegate 注册回调。
    var onHealthChange: ((Health) -> Void)?

    // ---------------------------------------------------------- 数据刷新

    func refresh(refreshStats: Bool) {
        fetchHealth()
        refreshKeyInfo()
        if refreshStats { fetchStats() }
    }

    /// 就绪态页面的扫描入口：只做存在性探测，不读凭据、不发请求。
    func scanAgents() {
        guard !agentScanning else { return }
        agentScanning = true
        let probes = AgentCatalog.probes
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var found: [AgentFinding] = []
            for probe in probes {
                if let hit = probe.detect() { found.append(hit) }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.agentFindings = found
                self.agentScanning = false
                self.agentScanned = true
            }
        }
    }

    var bridgedAgents: [AgentFinding] { agentFindings.filter { $0.bridged } }

    var agentSummaryText: String {
        guard agentScanned else { return "尚未扫描本机智能体" }
        if agentFindings.isEmpty { return "本机未检测到智能体" }
        return "本机 \(agentFindings.count) 个 · 可接入 \(bridgedAgents.count) 个"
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

    // ---------------------------------------------------------- 引导流程动作

    /// 进入引导（首次启动或用户从设置里重新运行）。不动任何已有配置。
    func beginOnboarding(reset: Bool = true) {
        if reset {
            onStage = .empty
            findings = []
            selectedAgentID = nil
            manualMode = false
            finishError = nil
            showExample = false
            keyRevealed = false
        }
        onboarding = true
        onModeChange?()
    }

    func startScan() {
        guard !scanning else { return }
        scanning = true
        scanFailed = false
        scanErrorText = ""
        finishError = nil
        findings = []
        selectedAgentID = nil
        manualMode = false
        onStage = .scanning
        scanCaption = "正在检查本机已安装的智能体…"

        let probes = AgentCatalog.probes
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // 读不到家目录说明连存在性检查都做不了，单独报失败而不是报「没装」。
            do {
                _ = try FileManager.default.contentsOfDirectory(atPath: NSHomeDirectory())
            } catch {
                let text = error.localizedDescription
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.scanning = false
                    self.scanFailed = true
                    self.scanErrorText = text
                    self.onStage = .scanning
                }
                return
            }
            for (index, probe) in probes.enumerated() {
                Thread.sleep(forTimeInterval: 0.14)
                let found = probe.detect()
                DispatchQueue.main.async {
                    guard let self, self.scanning else { return }
                    self.scanCaption = probe.caption
                    if let found, !self.findings.contains(where: { $0.id == found.id }) {
                        self.findings.append(found)
                    }
                    if index == probes.count - 1 { self.endScan() }
                }
            }
        }
    }

    func endScan() {
        scanning = false
        onStage = .results
        if selectedAgentID == nil, let first = findings.first(where: { $0.bridged }) {
            selectedAgentID = first.id
        }
    }

    func cancelScan() {
        scanning = false
        onStage = .results
        scanCaption = ""
    }

    /// 手动添加：跳过探测，直接把 TeleAgent 当作已指定目标。
    func useManualAdd() {
        manualMode = true
        selectedAgentID = "teleagent"
        scanCaption = ""
        finishError = nil
        onStage = .config
    }

    func select(_ agent: AgentFinding) {
        guard agent.bridged else {
            flash("\(agent.name) 暂不支持暴露；先接入 TeleAgent")
            return
        }
        selectedAgentID = agent.id
    }

    var canAdvance: Bool {
        guard let id = selectedAgentID else { return false }
        return id == "teleagent"
    }

    func advanceToConfig() {
        guard canAdvance else { return }
        finishError = nil
        showExample = false
        onStage = .config
    }

    func backFromConfig() {
        finishError = nil
        if manualMode { onStage = .empty } else { onStage = .results }
    }

    func toggleReveal() { keyRevealed.toggle() }

    /// 图标按钮的「已复制」反馈：只换图标 1.2 秒，不弹提示条。
    func markCopied(_ tag: String) {
        copiedTag = tag
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            if self?.copiedTag == tag { self?.copiedTag = nil }
        }
    }

    func copyBaseURLTagged(_ tag: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(bridgeURL + "/v1", forType: .string)
        markCopied(tag)
    }

    func copyKeyTagged(_ tag: String) {
        guard let key = readAPIKey() else {
            finishError = "未找到 \(apiKeyPath)"
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(key, forType: .string)
        markCopied(tag)
    }

    /// 完成引导：确保 Key 存在 → 探测 /healthz → 切到就绪界面；失败留在表单上。
    func finishOnboarding() {
        guard !finishing else { return }
        finishing = true
        finishError = nil

        if readAPIKey() == nil {
            do {
                try writeSecret(randomHex(24))
            } catch {
                finishing = false
                finishError = "写入密钥失败：\(error.localizedDescription)"
                return
            }
            refreshKeyInfo()
            kickstart()
        }

        probeHealth(attempt: 0)
    }

    private func probeHealth(attempt: Int) {
        guard let url = URL(string: bridgeURL + "/healthz") else {
            finishing = false
            finishError = "本地服务地址不可用：\(bridgeURL)"
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2.5
        URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                let ok = (response as? HTTPURLResponse)?.statusCode == 200
                if ok {
                    self.finishing = false
                    self.onboarding = false
                    self.page = .overview
                    self.onModeChange?()
                    self.refresh(refreshStats: true)
                } else if attempt < 3 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        self.probeHealth(attempt: attempt + 1)
                    }
                } else {
                    self.finishing = false
                    let reason = error?.localizedDescription ?? "没有返回 200"
                    self.finishError = "本地服务还没有应答（\(reason)）。Key 已保存，可以稍后点「完成并启动」重试，或到「运行」页查看日志。"
                }
            }
        }.resume()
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

// MARK: - 窗口应用
//
// 菜单栏面板是「瞄一眼」的入口，这里的窗口是「看清楚、做操作」的主界面。
// 遵循 macOS 常规窗口：左侧固定宽度侧边栏（透明底 + 选中态高亮），右侧内容区留白 24pt，
// 卡片沿用面板的 4% 前景填充；只有一种强调色，其余是中性灰与语义色。

enum Page: String, CaseIterable, Identifiable {
    case overview, agents, credential, models, requests, settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return "概览"
        case .agents: return "智能体"
        case .credential: return "凭据"
        case .models: return "模型"
        case .requests: return "请求"
        case .settings: return "设置"
        }
    }

    var symbol: String {
        switch self {
        case .overview: return "square.grid.2x2"
        case .agents: return "square.stack.3d.up"
        case .credential: return "key"
        case .models: return "cpu"
        case .requests: return "clock.arrow.circlepath"
        case .settings: return "gearshape"
        }
    }
}

enum WinTok {
    enum Sp {
        static let s: CGFloat = 10
        static let m: CGFloat = 16
        static let l: CGFloat = 24
    }

    enum F {
        static let screen = Font.system(size: 17, weight: .semibold)
        static let title = Font.system(size: 13, weight: .semibold)
        static let body = Font.system(size: 13)
        static let caption = Font.system(size: 11)
        static let mono = Font.system(size: 12, design: .monospaced)
        static let monoSmall = Font.system(size: 11, design: .monospaced)
    }
}

/// 把统计值转成人能读的文案（窗口与面板共用同一套口径）
enum Fmt {
    static func uptime(_ ms: Double) -> String {
        let seconds = Int(ms / 1000)
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3_600
        let minutes = (seconds % 3_600) / 60
        if days > 0 { return "\(days) 天 \(String(format: "%02d:%02d", hours, minutes))" }
        if hours > 0 { return "\(hours) 小时 \(minutes) 分" }
        return "\(minutes) 分钟"
    }

    static func expiry(_ ms: Double) -> String {
        guard ms > 0 else { return "—" }
        let date = Date(timeIntervalSince1970: ms / 1000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-M-d HH:mm"
        let days = (ms - Date().timeIntervalSince1970 * 1000) / 86_400_000
        return "\(formatter.string(from: date)) · 剩余 \(String(format: "%.1f", days)) 天"
    }

    static func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }
}

struct MainView: View {
    @ObservedObject var model: BridgeModel

    private struct ModelInfo {
        let id: String
        let name: String
        let blurb: String
    }

    private static let models = [
        ModelInfo(id: "chat-pro", name: "旗舰", blurb: "复杂推理与长文，最贵也最慢"),
        ModelInfo(id: "chat-lite", name: "智能", blurb: "日常编码与问答的默认选择"),
        ModelInfo(id: "chat-nano", name: "轻量", blurb: "分类、摘要等短平快任务"),
    ]

    var body: some View {
        Group {
            if model.onboarding {
                OnboardView(model: model)
            } else {
                HStack(spacing: 0) {
                    sidebar
                    Divider()
                    detail
                }
            }
        }
        .frame(minWidth: model.onboarding ? nil : 720, minHeight: model.onboarding ? nil : 520)
        .background(Color(nsColor: .windowBackgroundColor))
        .animation(.easeInOut(duration: 0.2), value: model.onboarding)
        .animation(.easeInOut(duration: 0.2), value: model.onStage)
    }

    // ---------------------------------------------------------- 侧边栏

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Tok.Sp.s) {
                CowbellMark()
                    .frame(width: 18, height: 18)
                Text("Cowbell")
                    .font(WinTok.F.title)
            }
            .padding(.horizontal, WinTok.Sp.m)
            .padding(.top, WinTok.Sp.l - 4)
            .padding(.bottom, WinTok.Sp.m)

            VStack(spacing: 2) {
                ForEach(Page.allCases) { page in
                    sideItem(page)
                }
            }
            .padding(.horizontal, Tok.Sp.s)

            Spacer(minLength: WinTok.Sp.m)

            VStack(alignment: .leading, spacing: Tok.Sp.s) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusTone.color)
                        .frame(width: 6, height: 6)
                    Text(statusText)
                        .font(Tok.F.caption)
                        .foregroundStyle(.secondary)
                }
                Text(versionText)
                    .font(Tok.F.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, WinTok.Sp.m)
            .padding(.bottom, WinTok.Sp.m)
        }
        .frame(width: 196)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    private func sideItem(_ page: Page) -> some View {
        let selected = model.page == page
        return Button {
            model.page = page
        } label: {
            HStack(spacing: Tok.Sp.s) {
                Image(systemName: page.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 18, alignment: .leading)
                Text(page.title)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Tok.Sp.s + 2)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.16) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(selected ? Color.primary : Color.secondary)
    }

    // ---------------------------------------------------------- 内容区

    private var detail: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: WinTok.Sp.m) {
                Text(model.page.title)
                    .font(WinTok.F.screen)
                switch model.page {
                case .overview: overviewPage
                case .agents: agentsPage
                case .credential: credentialPage
                case .models: modelsPage
                case .requests: requestsPage
                case .settings: settingsPage
                }
            }
            .padding(WinTok.Sp.l)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var overviewPage: some View {
        VStack(alignment: .leading, spacing: WinTok.Sp.m) {
            Card("状态") {
                VStack(alignment: .leading, spacing: Tok.Sp.m) {
                    HStack(alignment: .center, spacing: Tok.Sp.m) {
                        CowbellMark()
                            .frame(width: 44, height: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(statusHeadline)
                                .font(WinTok.F.title)
                            Text(statusDetail)
                                .font(Tok.F.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Pill(text: statusText, tone: statusTone)
                    }
                    Divider().opacity(0.35)
                    WideRow(label: "Base URL", value: bridgeURL + "/v1", mono: true)
                    WideRow(label: "凭据来源", value: model.health.reachable ? model.health.source : "—", mono: true)
                    WideRow(label: "凭据到期", value: Fmt.expiry(model.health.expiresAtMs),
                            tone: expiryTone)
                }
            }

            HStack(alignment: .top, spacing: WinTok.Sp.m) {
                Card("请求") {
                    VStack(spacing: Tok.Sp.s) {
                        WideRow(label: "累计", value: totalText)
                        WideRow(label: "失败", value: errorsText, tone: model.stats?.requests.errors ?? 0 > 0 ? .danger : nil)
                        WideRow(label: "队列", value: queueText)
                        WideRow(label: "限流", value: rateText)
                    }
                }
                Card("运行") {
                    VStack(spacing: Tok.Sp.s) {
                        WideRow(label: "时长", value: uptimeText)
                        WideRow(label: "默认模型", value: defaultModel)
                        WideRow(label: "端口", value: portText, mono: true)
                    }
                }
            }

            Card("本机智能体") {
                VStack(alignment: .leading, spacing: Tok.Sp.s) {
                    HStack(spacing: Tok.Sp.s) {
                        Image(systemName: "square.stack.3d.up")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                        Text(model.agentSummaryText)
                            .font(.body)
                        Spacer(minLength: Tok.Sp.s)
                        ActionButton("查看全部") { model.page = .agents }
                    }
                    if model.agentScanned, !model.agentFindings.isEmpty {
                        Text(agentNamesLine)
                            .font(Tok.F.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            Card("快捷操作") {
                HStack(spacing: Tok.Sp.s) {
                    ActionButton("复制 Base URL") { model.copyBaseURL() }
                    ActionButton("复制 API Key") { model.copyAPIKey() }
                    ActionButton("重启服务") { model.restartService() }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    /// 就绪态「智能体」页：把本机探测结果和「哪些已经暴露 API」摆在明面上。
    private var agentsPage: some View {
        VStack(alignment: .leading, spacing: WinTok.Sp.m) {
            Card("暴露状态") {
                VStack(spacing: Tok.Sp.s) {
                    WideRow(label: "本地 API", value: model.health.reachable ? "已暴露" : "未暴露",
                            tone: model.health.reachable ? .ok : .warn)
                    WideRow(label: "Base URL", value: bridgeURL + "/v1", mono: true)
                    WideRow(label: "API Key", value: model.keyExists ? "已生成" : "未生成",
                            tone: model.keyExists ? .ok : .warn)
                    WideRow(label: "接入的智能体", value: bridgedAgentText)
                }
            }

            Card("本机检测到的智能体") {
                VStack(alignment: .leading, spacing: 0) {
                    if model.agentScanning {
                        HStack(spacing: Tok.Sp.s) {
                            Text("正在扫描本机…")
                                .font(Tok.F.caption)
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, Tok.Sp.s)
                    }

                    let list = model.agentFindings
                    ForEach(Array(list.enumerated()), id: \.element.id) { index, agent in
                        if index > 0 { Divider().opacity(0.25) }
                        agentRow(agent)
                    }

                    if model.agentScanned, list.isEmpty {
                        Text("没有检测到已安装的智能体。可重新扫描，或在设置里再跑一遍引导。")
                            .font(Tok.F.caption)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, Tok.Sp.s)
                    }

                    Divider().opacity(0.25)
                    HStack(spacing: Tok.Sp.s) {
                        ActionButton(model.agentScanning ? "扫描中…" : "重新扫描") { model.scanAgents() }
                        Spacer(minLength: 0)
                        Text("只检查安装路径，不读取任何凭据")
                            .font(Tok.F.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.top, Tok.Sp.s)
                }
            }
        }
        .onAppear {
            if !model.agentScanned, !model.agentScanning { model.scanAgents() }
        }
    }

    private var bridgedAgentText: String {
        if let agent = model.bridgedAgents.first { return agent.name }
        return "—"
    }

    private var agentNamesLine: String {
        model.agentFindings.map(\.name).joined(separator: " · ")
    }

    private func agentRow(_ agent: AgentFinding) -> some View {
        HStack(alignment: .center, spacing: Tok.Sp.m) {
            Image(systemName: agent.symbol)
                .font(.system(size: 15))
                .frame(width: 22)
                .foregroundStyle(agent.bridged ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: Tok.Sp.s) {
                    Text(agent.name)
                        .font(WinTok.F.title)
                    Pill(text: agent.pillText, tone: agent.pillTone)
                    Spacer(minLength: 0)
                    Pill(text: agent.bridged ? "已暴露 API" : "仅检测到",
                         tone: agent.bridged ? .accent : .muted)
                }
                Text(agent.detail)
                    .font(Tok.F.monoSmall)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.vertical, 6)
    }

    private var credentialPage: some View {
        VStack(alignment: .leading, spacing: WinTok.Sp.m) {
            Card("上游凭据") {
                VStack(spacing: Tok.Sp.s) {
                    WideRow(label: "来源", value: model.health.reachable ? model.health.source : "—", mono: true)
                    WideRow(label: "到期", value: Fmt.expiry(model.health.expiresAtMs), tone: expiryTone)
                    WideRow(label: "状态", value: model.health.ok ? "有效" : "异常",
                            tone: model.health.ok ? .ok : .danger)
                }
            }

            Card("本机 API Key") {
                VStack(alignment: .leading, spacing: Tok.Sp.m) {
                    HStack(spacing: Tok.Sp.s) {
                        Text(model.keyMask)
                            .font(WinTok.F.mono)
                            .foregroundStyle(model.keyExists ? .primary : .secondary)
                            .textSelection(.enabled)
                        Spacer(minLength: Tok.Sp.s)
                        ActionButton("复制") { model.copyAPIKey() }
                    }
                    HStack(spacing: Tok.Sp.s) {
                        ActionButton("重新生成") { model.requestReset() }
                        ActionButton("复制配置") { model.copyFullConfig() }
                        Spacer(minLength: 0)
                    }
                    Text("客户端把 Key 填进 Authorization: Bearer；重新生成会让旧 Key 立刻失效。")
                        .font(Tok.F.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var modelsPage: some View {
        VStack(alignment: .leading, spacing: WinTok.Sp.m) {
            Card("可用模型") {
                VStack(spacing: 0) {
                    ForEach(Array(Self.models.enumerated()), id: \.offset) { index, item in
                        if index > 0 { Divider().opacity(0.25) }
                        HStack(alignment: .center, spacing: Tok.Sp.m) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: Tok.Sp.s) {
                                    Text(item.name)
                                        .font(WinTok.F.title)
                                    Text(item.id)
                                        .font(Tok.F.mono)
                                        .foregroundStyle(.secondary)
                                    if item.id == defaultModel {
                                        Pill(text: "默认", tone: .accent)
                                    }
                                }
                                Text(item.blurb)
                                    .font(Tok.F.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, Tok.Sp.s)
                    }
                }
            }
            Card("能力") {
                VStack(spacing: Tok.Sp.s) {
                    WideRow(label: "上下文窗口", value: "100K tokens")
                    WideRow(label: "单次输出", value: "16K tokens")
                    WideRow(label: "流式", value: "支持 SSE")
                    WideRow(label: "内置工具", value: "关闭（纯对话）")
                }
            }
        }
    }

    private var requestsPage: some View {
        Card("最近请求") {
            VStack(spacing: 0) {
                HStack(spacing: Tok.Sp.s) {
                    Text("时间").frame(width: 70, alignment: .leading)
                    Text("模型").frame(width: 90, alignment: .leading)
                    Text("流式").frame(width: 44, alignment: .leading)
                    Text("状态").frame(width: 50, alignment: .trailing)
                    Text("耗时").frame(width: 60, alignment: .trailing)
                    Spacer(minLength: 0)
                }
                .font(Tok.F.caption)
                .foregroundStyle(.secondary)
                .padding(.bottom, Tok.Sp.xs)

                Divider().opacity(0.35)

                if let stats = model.stats, !stats.recent.isEmpty {
                    ForEach(Array(stats.recent.enumerated()), id: \.offset) { _, entry in
                        HStack(spacing: Tok.Sp.s) {
                            Text(Fmt.clock(entry.date))
                                .frame(width: 70, alignment: .leading)
                            Text(entry.model)
                                .frame(width: 90, alignment: .leading)
                            Text(entry.stream == true ? "是" : "否")
                                .frame(width: 44, alignment: .leading)
                                .foregroundStyle(.secondary)
                            Text("\(entry.status)")
                                .frame(width: 50, alignment: .trailing)
                                .foregroundStyle(entry.failed ? Tone.danger.color : Tone.ok.color)
                            Text("\(Int(entry.ms))ms")
                                .frame(width: 60, alignment: .trailing)
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                        .font(Tok.F.monoSmall)
                        .padding(.vertical, 5)
                        if entry.error != nil || entry.failed {
                            HStack {
                                Text(entry.error ?? "请求失败")
                                    .font(Tok.F.caption)
                                    .foregroundStyle(Tone.danger.color)
                                    .lineLimit(2)
                                Spacer(minLength: 0)
                            }
                            .padding(.bottom, Tok.Sp.xs)
                        }
                    }
                } else {
                    Text(model.stats == nil ? "读取中…" : "暂无请求（自上次重启起）")
                        .font(Tok.F.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, Tok.Sp.m)
                }
            }
        }
    }

    private var settingsPage: some View {
        VStack(alignment: .leading, spacing: WinTok.Sp.m) {
            Card("服务") {
                VStack(spacing: Tok.Sp.s) {
                    WideRow(label: "监听", value: bridgeURL, mono: true)
                    WideRow(label: "配置文件", value: confDir, mono: true)
                    HStack(spacing: Tok.Sp.s) {
                        ActionButton("打开日志") { model.openLogs() }
                        ActionButton("打开配置目录") { model.openConfDir() }
                        ActionButton("重启服务") { model.restartService() }
                        Spacer(minLength: 0)
                    }
                    .padding(.top, Tok.Sp.xs)
                }
            }
            Card("关于") {
                VStack(spacing: Tok.Sp.s) {
                    WideRow(label: "版本", value: versionText)
                    WideRow(label: "限流", value: limitText)
                    WideRow(label: "进程", value: model.stats == nil ? "—" : "运行中")
                }
            }
            Divider().opacity(0.35)
            HStack {
                ActionButton("退出 Cowbell") { model.quit() }
                Spacer(minLength: 0)
            }
        }
    }

    // ---------------------------------------------------------- 派生状态

    private var statusText: String {
        if !model.health.reachable { return "未响应" }
        return model.health.ok ? "运行中" : "凭据异常"
    }

    private var statusTone: Tone {
        if !model.health.reachable { return .danger }
        return model.health.ok ? .ok : .warn
    }

    private var statusHeadline: String {
        if !model.health.reachable { return "桥接服务没有响应" }
        return model.health.ok ? "桥接服务在运行" : "上游凭据需要处理"
    }

    private var statusDetail: String {
        if !model.health.reachable {
            return "无法连接 \(bridgeURL)，检查进程或端口占用。"
        }
        return model.health.ok
            ? "本机 OpenAI 兼容端点已就绪，客户端可直接接入。"
            : "凭据已过期或失效，到「凭据」页重新生成上游登录。"
    }

    private var expiryTone: Tone? {
        guard let days = model.health.expiresInDays else { return nil }
        if days < 0 { return .danger }
        if days < 3 { return .warn }
        return nil
    }

    private var defaultModel: String {
        model.stats?.default_model ?? "chat-pro"
    }

    private var portText: String {
        String(URL(string: bridgeURL)?.port ?? 8642)
    }

    private var totalText: String {
        guard let stats = model.stats else { return "—" }
        return "\(stats.requests.total) 次"
    }

    private var errorsText: String {
        guard let stats = model.stats else { return "—" }
        return "\(stats.requests.errors) 次"
    }

    private var queueText: String {
        guard let stats = model.stats else { return "—" }
        return stats.requests.pending == 0 ? "空闲" : "\(stats.requests.pending) 个等待"
    }

    private var rateText: String {
        guard let stats = model.stats else { return "串行 · ≥1500ms" }
        return "串行 · ≥\(stats.rate.min_interval_ms)ms"
    }

    private var uptimeText: String {
        guard let stats = model.stats else { return "—" }
        return Fmt.uptime(stats.uptime_ms)
    }

    private var limitText: String {
        "并发 1 · 间隔 ≥1500ms"
    }

    private var versionText: String {
        if let bundle = Bundle.main.infoDictionary,
           let short = bundle["CFBundleShortVersionString"] as? String,
           let build = bundle["CFBundleVersion"] as? String {
            return "v\(short) (\(build))"
        }
        return "v1.2.0"
    }
}

/// 宽行：标签在左、值在右，值可以长（URL、路径）
struct WideRow: View {
    let label: String
    let value: String
    var mono = false
    var tone: Tone?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: WinTok.Sp.s) {
            Text(label)
                .font(WinTok.F.body)
                .foregroundStyle(.secondary)
                .frame(width: 96, alignment: .leading)
            Text(value)
                .font(mono ? WinTok.F.mono : WinTok.F.body)
                .foregroundStyle(tone?.color ?? .primary)
                .textSelection(.enabled)
                .lineLimit(2)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct ActionButton: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(Tok.F.body)
                .padding(.horizontal, Tok.Sp.m)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: Tok.R.control, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 侧边栏与应用内的小牛铃：用 SF Symbols 的 bell 近似，和图标同色系
struct CowbellMark: View {
    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            ZStack {
                RoundedRectangle(cornerRadius: side * 0.24, style: .continuous)
                    .fill(
                        LinearGradient(colors: [Color(red: 0.49, green: 0.69, blue: 1.0),
                                                Color(red: 0.11, green: 0.31, blue: 0.82)],
                                       startPoint: .top, endPoint: .bottom)
                    )
                Image(systemName: "bell.fill")
                    .font(.system(size: side * 0.56, weight: .medium))
                    .foregroundStyle(.white)
            }
        }
    }
}

// MARK: - 引导界面（P0 欢迎 / P1 扫描 / P2 结果 / P3 暴露配置）

struct OnboardView: View {
    @ObservedObject var model: BridgeModel

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch model.onStage {
                case .empty: emptyPage
                case .scanning: scanningPage
                case .results: resultsPage
                case .config: configPage
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 28)
            .padding(.top, 18)
            footer
        }
        .frame(width: 560, height: 560)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // ---------------------------------------------------------- P0 欢迎

    private var emptyPage: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 16)
            CowbellMark()
                .frame(width: 96, height: 96)
                .saturation(0.4)
            Text("欢迎使用 Cowbell")
                .font(.system(size: 21, weight: .semibold))
                .padding(.top, 22)
            Text("把本机智能体的能力，变成一行标准 OpenAI 接口。\n先看看这台机器上已经有什么。")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .padding(.top, 8)
            Button(action: { model.startScan() }) {
                Text("扫描本机智能体")
                    .font(.system(size: 13, weight: .medium))
                    .frame(minWidth: 148)
                    .padding(.vertical, 3)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .padding(.top, 26)
            Button("手动添加") { model.useManualAdd() }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(.top, 14)
            Spacer(minLength: 16)
        }
        .frame(maxWidth: .infinity)
    }

    // ---------------------------------------------------------- P1 扫描

    private var failedCaption: String {
        model.scanErrorText.isEmpty ? "读取本机目录时出错。" : "读取本机目录失败：\(model.scanErrorText)"
    }

    // ---------------------------------------------------------- P1 扫描

    private var scanningPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                if model.scanFailed {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(Tone.warn.color)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(model.scanFailed ? "扫描没有完成" : "正在扫描本机智能体")
                    .font(.system(size: 17, weight: .semibold))
            }
            Text(model.scanFailed ? failedCaption : (model.scanCaption.isEmpty ? "正在准备…" : model.scanCaption))
                .font(.system(size: 12))
                .foregroundStyle(model.scanFailed ? Tone.warn.color : Color.secondary)
                .padding(.top, 6)
                .fixedSize(horizontal: false, vertical: true)
                .animation(.easeInOut(duration: 0.2), value: model.scanCaption)

            if model.scanFailed {
                Text("Cowbell 只做本机存在性检查，不读取这些应用的内容。确认磁盘权限后可以重试。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 20)
            } else if !model.findings.isEmpty {
                VStack(spacing: 0) {
                    ForEach(model.findings) { agent in
                        HStack(spacing: 10) {
                            Image(systemName: agent.symbol)
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                                .frame(width: 22)
                            Text(agent.name)
                                .font(.system(size: 13))
                            Spacer(minLength: 8)
                            Pill(text: agent.pillText, tone: agent.pillTone)
                        }
                        .padding(.vertical, 8)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .padding(.top, 18)
                .animation(.easeOut(duration: 0.2), value: model.findings.count)
            }
            Spacer(minLength: 0)
        }
    }

    // ---------------------------------------------------------- P2 结果

    private var resultsPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(resultsTitle)
                    .font(.system(size: 17, weight: .semibold))
                if !model.findings.isEmpty {
                    Text("\(model.findings.count)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                }
            }
            Text(resultsSubtitle)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(.top, 5)
                .fixedSize(horizontal: false, vertical: true)

            if model.findings.isEmpty {
                emptyFindingsBox
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(model.findings) { agent in
                            agentRow(agent)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .padding(.top, 14)
            }
            Spacer(minLength: 0)
        }
    }

    private var resultsTitle: String {
        if model.findings.isEmpty { return "没有找到可接入的智能体" }
        return "找到这些智能体"
    }

    private var resultsSubtitle: String {
        if model.findings.isEmpty {
            if model.scanFailed {
                return "上次扫描没有完成，先重试一次；仍然不行的话可以手动添加。"
            }
            return "Cowbell 需要 TeleAgent 提供模型能力。装上之后回来点「重新扫描」，或者点「手动添加」直接填写。"
        }
        if model.manualMode {
            return "这是手动指定的目标，没有做本机扫描。"
        }
        return "TeleAgent 可以立即接入；其他智能体这版只做识别。"
    }

    private var emptyFindingsBox: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "questionmark.folder")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("先看看这些？")
                        .font(.system(size: 12, weight: .medium))
                    Text("下面这些常见智能体还没有安装记录。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(Array(AgentCatalog.suggestions.prefix(4)), id: \.id) { probe in
                HStack(spacing: 10) {
                    Image(systemName: probe.symbol)
                        .font(.system(size: 12))
                        .frame(width: 20)
                    Text(probe.name)
                        .font(.system(size: 12))
                    Spacer(minLength: 8)
                    Text("未安装")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                .opacity(0.4)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        )
        .padding(.top, 16)
    }

    private func agentRow(_ agent: AgentFinding) -> some View {
        let selected = model.selectedAgentID == agent.id
        return HStack(spacing: 12) {
            Image(systemName: agent.symbol)
                .font(.system(size: 14))
                .foregroundStyle(agent.bridged ? .primary : .secondary)
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )
            VStack(alignment: .leading, spacing: 3) {
                Text(agent.name)
                    .font(.system(size: 13, weight: .medium))
                Text(agent.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Pill(text: agent.pillText, tone: agent.pillTone)
            Image(systemName: agent.bridged ? "chevron.right" : "minus")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(agent.bridged ? 0.8 : 0.4))
        }
        .padding(.horizontal, 12)
        .frame(height: 56)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.035))
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            if agent.bridged {
                model.select(agent)
                model.advanceToConfig()
            }
        }
        .onTapGesture { model.select(agent) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(agent.bridged
            ? "\(agent.name)，\(agent.pillText)，可配置暴露"
            : "\(agent.name)，\(agent.pillText)，暂不支持接入")
    }

    // ---------------------------------------------------------- P3 暴露配置

    private var configPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Text("本机智能体").foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(.tertiary)
                Text("TeleAgent").foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(.tertiary)
                Text("暴露配置")
            }
            .font(.system(size: 11))

            Text("把模型能力接到客户端")
                .font(.system(size: 17, weight: .semibold))
                .padding(.top, 10)
            Text("TeleAgent 已经登录。下面这组地址和密钥可以填进任何支持 OpenAI 接口的客户端。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 5)

            Card("连接地址") {
                HStack(spacing: 8) {
                    Text(bridgeURL + "/v1")
                        .font(WinTok.F.mono)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    CopyIconButton(model: model, tag: "url", systemName: "doc.on.doc", label: "复制 Base URL") {
                        model.copyBaseURLTagged("url")
                    }
                }
            }
            .padding(.top, 16)

            Card("API Key") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Text(keyDisplay)
                            .font(WinTok.F.mono)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 8)
                        IconAction(systemName: model.keyRevealed ? "eye.slash" : "eye",
                                   label: model.keyRevealed ? "隐藏 API Key" : "显示 API Key") {
                            model.toggleReveal()
                        }
                        CopyIconButton(model: model, tag: "key", systemName: "doc.on.doc", label: "复制 API Key") {
                            model.copyKeyTagged("key")
                        }
                        IconAction(systemName: "arrow.triangle.2.circlepath", label: "重新生成 API Key") {
                            model.requestReset()
                        }
                    }
                    Text("Key 只保存在本机 \(apiKeyPath)。重新生成会让旧 Key 立即失效。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 10)

            exampleSection
                .padding(.top, 10)

            if let error = model.finishError {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Tone.warn.color)
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(Tone.warn.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 10)
            }
            Spacer(minLength: 0)
        }
    }

    private var keyDisplay: String {
        if !model.keyExists { return "尚未生成 · 完成时自动创建" }
        if model.keyRevealed { return readAPIKey() ?? model.keyMask }
        return model.keyMask
    }

    private var exampleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: { model.showExample.toggle() }) {
                HStack(spacing: 5) {
                    Image(systemName: model.showExample ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                    Text("客户端接入示例")
                        .font(.system(size: 11))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if model.showExample {
                Text("""
                curl \(bridgeURL)/v1/chat/completions \\
                  -H "Authorization: Bearer <API Key>" \\
                  -H "Content-Type: application/json" \\
                  -d '{"model":"chat-lite","messages":[{"role":"user","content":"你好"}]}'
                """)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .foregroundStyle(.secondary)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                )
            }
        }
    }

    // ---------------------------------------------------------- 底栏

    private var footer: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                footerLeading
                Spacer(minLength: 0)
                footerTrailing
            }
            .padding(.horizontal, 20)
            .frame(height: 56)
        }
    }

    @ViewBuilder
    private var footerLeading: some View {
        switch model.onStage {
        case .empty:
            Text("扫描只读取本机应用与配置目录，不会联网。")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        case .scanning:
            if model.scanFailed {
                plainButton("手动添加") { model.useManualAdd() }
            } else {
                Text("随时可以取消，已找到的会保留。")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
        case .results:
            plainButton("返回") { model.beginOnboarding() }
        case .config:
            plainButton("上一步") { model.backFromConfig() }
        }
    }

    @ViewBuilder
    private var footerTrailing: some View {
        switch model.onStage {
        case .empty:
            EmptyView()
        case .scanning:
            if model.scanFailed {
                primaryButton("重新扫描") { model.startScan() }
            } else {
                plainButton("取消扫描") { model.cancelScan() }
            }
        case .results:
            HStack(spacing: 14) {
                plainButton("重新扫描") { model.startScan() }
                primaryButton("下一步", disabled: !model.canAdvance) { model.advanceToConfig() }
            }
        case .config:
            HStack(spacing: 12) {
                if model.finishing {
                    ProgressView().controlSize(.small)
                }
                primaryButton(model.finishing ? "正在启动…" : "完成并启动",
                              disabled: model.finishing) { model.finishOnboarding() }
            }
        }
    }

    // ---------------------------------------------------------- 控件

    private func plainButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func primaryButton(_ title: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .frame(minWidth: 84)
                .padding(.vertical, 3)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(disabled)
        .keyboardShortcut(.defaultAction)
    }
}

/// 图标按钮：24×24 命中区，复制类按钮在 1.2 秒内换成对勾。
struct IconAction: View {
    let systemName: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.secondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

struct CopyIconButton: View {
    @ObservedObject var model: BridgeModel
    let tag: String
    let systemName: String
    let label: String
    let action: () -> Void

    var body: some View {
        let copied = model.copiedTag == tag
        return Button(action: action) {
            Image(systemName: copied ? "checkmark" : systemName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(copied ? Tone.ok.color : Color.secondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

// MARK: - AppKit 外壳

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private let model = BridgeModel()
    private var timer: Timer?
    private var panel: NSHostingController<PanelView>!
    private var mainWindow: NSWindow?
    /// 最近一次真正应用过的窗口模式（false = 就绪态，true = 引导态）；用于避免重复套用几何尺寸。
    private var lastAppliedWindowMode: Bool?
    private var handoffObserver: NSObjectProtocol?

    /// 第二个实例（双击 app / open -a）用来通知首个实例「把窗口打开」。
    static let showWindowNote = Notification.Name("com.hu.cowbell.show-window")

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 单实例：boot 由 launchd 起一份常驻进程；用户双击 app 时若已有实例在跑，
        // 就只发一条跨进程通知请它开窗，然后自身退出，不再出现第二个菜单栏图标。
        let myPid = ProcessInfo.processInfo.processIdentifier
        let snapshotMode = ProcessInfo.processInfo.environment["COWBELL_SNAPSHOT"] != nil
            || ProcessInfo.processInfo.environment["COWBELL_WINDOW_SNAPSHOT"] != nil
            || ProcessInfo.processInfo.environment["COWBELL_SELFTEST_STATUS"] == "1"
        let sameBundle = NSRunningApplication.runningApplications(withBundleIdentifier: "com.hu.cowbell.menubar")
        if !snapshotMode, sameBundle.contains(where: { $0.processIdentifier != myPid }) {
            DistributedNotificationCenter.default().postNotificationName(
                Self.showWindowNote, object: nil, userInfo: nil, deliverImmediately: true)
            NSApp.terminate(nil)
            return
        }
        handoffObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.showWindowNote, object: nil, queue: .main
        ) { [weak self] _ in
            self?.showMainWindow()
        }

        // 固定长度：.variableLength 在图片尚未布局时会把宽度压成 0，图标就“看不见”了。
        statusItem = NSStatusBar.system.statusItem(withLength: 24)
        if let button = statusItem.button {
            button.image = Self.dotImage(color: Self.dotColor(model.health))
            button.imageScaling = .scaleNone
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(togglePanel)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "Cowbell"
        }

        model.onHealthChange = { [weak self] health in
            self?.statusItem.button?.image = Self.dotImage(color: Self.dotColor(health))
        }
        model.onModeChange = { [weak self] in
            self?.applyWindowMode()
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
            let windowVisible = self.mainWindow?.isVisible ?? false
            // 保险措施：刷新会让 SwiftUI 重渲染，NSHostingController 有把自身理想尺寸
            // 反推给窗口的风险（用户报的「缩放后自己弹回」）。刷新前记录窗口几何，
            // 刷新后若窗口被程序性改动（且用户没在拖拽），立即还原；再补一次异步
            // 校验兜住下一个 runloop 才生效的尺寸推送。
            let pinnedFrame = self.mainWindow?.frame
            self.model.refresh(refreshStats: self.popover.isShown || windowVisible)
            self.restorePinnedFrame(pinnedFrame)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.restorePinnedFrame(pinnedFrame)
            }
        }

        // 开发辅助：以 COWBELL_OPEN_PANEL=1 启动时自动展开面板，便于截图核对。
        if ProcessInfo.processInfo.environment["COWBELL_OPEN_PANEL"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.showPanel()
            }
        }

        // 开发辅助：COWBELL_OPEN_WINDOW=1 启动时直接打开主窗口。
        if ProcessInfo.processInfo.environment["COWBELL_OPEN_WINDOW"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.showMainWindow()
            }
        }

        // 回归自测：COWBELL_SELFTEST_STATUS=1 打印状态项的真实状态（是否可见、按钮与
        // 所在窗口几何、图标像素尺寸与平均色），用来在不依赖录屏权限的情况下核对
        // 「菜单栏图标到底有没有、是不是真的画出了有色圆点」。
        if ProcessInfo.processInfo.environment["COWBELL_SELFTEST_STATUS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { NSApp.terminate(nil); return }
                let item = self.statusItem
                let button = item?.button
                let win = button?.window
                var size = "nil"
                var mean = "nil"
                var opaquePixels = 0
                if let img = button?.image, let tiff = img.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: tiff) {
                    var r = 0.0, g = 0.0, b = 0.0, n = 0.0
                    for y in stride(from: 0, to: rep.pixelsHigh, by: 2) {
                        for x in stride(from: 0, to: rep.pixelsWide, by: 2) {
                            guard let c = rep.colorAt(x: x, y: y) else { continue }
                            if c.alphaComponent > 0.5 {
                                r += Double(c.redComponent)
                                g += Double(c.greenComponent)
                                b += Double(c.blueComponent)
                                n += 1
                            }
                        }
                    }
                    opaquePixels = Int(n)
                    size = "\(rep.pixelsWide)x\(rep.pixelsHigh)"
                    if n > 0 {
                        mean = String(format: "r%.2f g%.2f b%.2f", r / n, g / n, b / n)
                    }
                }
                let bf = button?.frame ?? .zero
                let wf = win?.frame ?? .zero
                let screenFrame = win?.screen?.frame ?? .zero
                print("SELFTEST_STATUS itemExists=\(item != nil) "
                    + "isVisible=\(item?.isVisible.description ?? "nil") "
                    + "length=\(Int(item?.length ?? -1)) "
                    + "button=\(Int(bf.origin.x)),\(Int(bf.origin.y)) \(Int(bf.width))x\(Int(bf.height)) "
                    + "windowVisible=\(win?.isVisible.description ?? "nil") "
                    + "window=\(Int(wf.origin.x)),\(Int(wf.origin.y)) \(Int(wf.width))x\(Int(wf.height)) "
                    + "screenHeight=\(Int(screenFrame.height)) "
                    + "imageSize=\(size) opaqueSamples=\(opaquePixels) mean=\(mean) "
                    + "isTemplate=\(button?.image?.isTemplate.description ?? "nil")")
                // 把状态项所在窗口自身的绘制内容存成 PNG，核对圆点确实被画出来。
                if let path = ProcessInfo.processInfo.environment["COWBELL_SELFTEST_STATUS_PNG"],
                   let cv = win?.contentView, let rep = cv.bitmapImageRepForCachingDisplay(in: cv.bounds) {
                    cv.cacheDisplay(in: cv.bounds, to: rep)
                    if let data = rep.representation(using: .png, properties: [:]) {
                        try? data.write(to: URL(fileURLWithPath: path))
                        print("SELFTEST_STATUS_PNG \(path) \(rep.pixelsWide)x\(rep.pixelsHigh)")
                    }
                }
                fflush(stdout)
                NSApp.terminate(nil)
            }
            return
        }

        // 开发辅助：COWBELL_WINDOW_SNAPSHOT=<png 路径> 时把主窗口渲染成 PNG 后退出，
        // 用于不依赖录屏权限的视觉核对。COWBELL_WINDOW_PAGE 可指定要截哪一页。
        if let path = ProcessInfo.processInfo.environment["COWBELL_WINDOW_SNAPSHOT"] {
            if let name = ProcessInfo.processInfo.environment["COWBELL_WINDOW_PAGE"] {
                if let page = Page(rawValue: name) {
                    model.page = page
                } else if let stage = OnboardStage(rawValue: name) {
                    prepareOnboardSnapshot(stage)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.buildMainWindow()
                self?.mainWindow?.orderFrontRegardless()
                // 回归自测：COWBELL_SELFTEST_RESIZE=1 时先把窗口拉大，再触发一次刷新，
                // 然后打印刷新前后的窗口尺寸。用来验证「缩放后自己弹回」不再复现。
                if ProcessInfo.processInfo.environment["COWBELL_SELFTEST_RESIZE"] == "1" {
                    let before = self?.mainWindow?.frame.size ?? .zero
                    self?.mainWindow?.setContentSize(NSSize(width: 1000, height: 700))
                    let resized = self?.mainWindow?.frame.size ?? .zero
                    self?.model.refresh(refreshStats: true)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        self?.model.refresh(refreshStats: true)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                        let after = self?.mainWindow?.frame.size ?? .zero
                        print("SELFTEST_RESIZE default=\(Int(before.width))x\(Int(before.height)) "
                            + "resized=\(Int(resized.width))x\(Int(resized.height)) "
                            + "afterRefresh=\(Int(after.width))x\(Int(after.height))")
                        self?.writeWindowSnapshot(to: path)
                        NSApp.terminate(nil)
                    }
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                    self?.writeWindowSnapshot(to: path)
                    NSApp.terminate(nil)
                }
            }
        }

        // 开发辅助：COWBELL_SNAPSHOT=<png 路径> 时把面板自身渲染成 PNG 后退出。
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

    private func writeWindowSnapshot(to path: String) {
        guard let window = mainWindow, let view = window.contentView else { return }
        view.layoutSubtreeIfNeeded()
        let bounds = view.bounds
        guard let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        view.cacheDisplay(in: bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
    }

    /// 快照辅助：把模型切到指定引导阶段（不真正扫描，直接用探测结果构造）。
    private func prepareOnboardSnapshot(_ stage: OnboardStage) {
        model.beginOnboarding()
        if stage == .scanning {
            model.onStage = .scanning
            model.scanCaption = "正在检查 TeleAgent…"
            var found = model.findings
            if let tele = AgentCatalog.probes.first(where: { $0.id == "teleagent" })?.detect() {
                found.append(tele)
            }
            if let cc = AgentCatalog.probes.first(where: { $0.id == "claude-code" })?.detect() {
                found.append(cc)
            }
            model.findings = found
        } else if stage == .results {
            // COWBELL_FINDINGS=1 时带上真实探测结果，用于核对列表态；默认保持空态。
            if ProcessInfo.processInfo.environment["COWBELL_FINDINGS"] == "1" {
                var found = model.findings
                for id in ["teleagent", "claude-code", "cursor"] {
                    if let f = AgentCatalog.probes.first(where: { $0.id == id })?.detect() {
                        found.append(f)
                    }
                }
                model.findings = found
            }
            model.endScan()
        } else if stage == .config {
            model.endScan()
            if model.canAdvance {
                model.advanceToConfig()
            } else {
                model.useManualAdd()
            }
        }
    }

    // ---------------------------------------------------------- 主窗口

    /// 主窗口只创建一次；关闭后下次点「打开 Cowbell」重新构建，保持内存干净。
    private func buildMainWindow() {
        if mainWindow != nil { return }

        // 首次启动（还没有 api-key）进入引导流程；已完成引导的直接进就绪态。
        if !model.onboarding, readAPIKey() == nil {
            model.beginOnboarding()
        }

        let root = MainView(model: model)
        let controller = NSHostingController(rootView: root)
        // 关键修复：NSHostingController 默认会把自己的首选尺寸持续「推」给窗口，
        // SwiftUI 内容一重渲染（15 秒刷新、健康变化）就会把用户拉好的窗口打回原形，
        // 表现为「缩放窗口后一直自己弹回」。只保留最小尺寸约束，其余交给用户。
        if #available(macOS 13.0, *) {
            controller.sizingOptions = [.minSize]
        }
        let window = NSWindow(contentViewController: controller)
        window.title = "Cowbell"
        window.subtitle = bridgeURL
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        if !model.onboarding { window.styleMask.insert(.resizable) }
        window.titlebarAppearsTransparent = false
        window.titleVisibility = .visible
        window.isReleasedWhenClosed = false
        if model.onboarding {
            window.contentMinSize = NSSize(width: 560, height: 560)
        } else {
            window.contentMinSize = NSSize(width: 720, height: 520)
        }
        // 自动记忆的尺寸名必须放在手动设尺寸之前：先让它恢复上次的窗口框，
        // 只有恢复不到时才用默认尺寸 + 居中。原来的顺序是先 center 再挂
        // autosave 名，导致每次重建窗口都会把用户的尺寸盖掉。
        let autosaveName = model.onboarding ? "CowbellOnboardWindow" : "CowbellMainWindow"
        window.setFrameAutosaveName(autosaveName)
        if !window.setFrameUsingName(autosaveName) {
            if model.onboarding {
                window.setContentSize(NSSize(width: 560, height: 560))
            } else {
                window.setContentSize(NSSize(width: 820, height: 580))
            }
            window.center()
        }
        window.delegate = self
        mainWindow = window
    }

    /// 刷新期间的几何守护：只还原「非用户操作」造成的窗口尺寸/位置变化。
    /// 用户正在拖拽（inLiveResize）时完全不动，避免打断缩放。
    private func restorePinnedFrame(_ pinned: NSRect?) {
        guard let window = mainWindow, !window.inLiveResize,
              let pinned, window.frame != pinned else { return }
        window.setFrame(pinned, display: false)
    }

    /// 引导 ⇆ 就绪切换时调整窗口：引导态固定 560×560 不可缩放，就绪态恢复自由尺寸。
    /// 幂等保护：模式没变就完全不动窗口，避免重复触发时覆盖用户当前尺寸。
    private func applyWindowMode() {
        guard let window = mainWindow else { return }
        let onboarding = model.onboarding
        if lastAppliedWindowMode == onboarding { return }
        lastAppliedWindowMode = onboarding
        if onboarding {
            window.styleMask.remove(.resizable)
            window.contentMinSize = NSSize(width: 560, height: 560)
            window.setContentSize(NSSize(width: 560, height: 560))
        } else {
            window.contentMinSize = NSSize(width: 720, height: 520)
            window.styleMask.insert(.resizable)
            let autosaveName = "CowbellMainWindow"
            window.setFrameAutosaveName(autosaveName)
            if !window.setFrameUsingName(autosaveName) {
                window.setContentSize(NSSize(width: 820, height: 580))
                window.center()
            }
        }
    }

    @objc private func showMainWindow() {
        buildMainWindow()
        model.refresh(refreshStats: true)
        NSApp.activate(ignoringOtherApps: true)
        mainWindow?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        // 关掉窗口后释放 SwiftUI 树，下次打开重新构建（LSUIElement 下应用本身仍在运行）
        if (notification.object as? NSWindow) === mainWindow {
            mainWindow?.contentViewController = nil
            mainWindow = nil
            lastAppliedWindowMode = nil
        }
    }

    /// 用户再次双击 app、或在 Finder 里「打开」本 app 时，LaunchServices 会给已有实例
    /// 发 reopen 事件（LSUIElement 应用不会自动亮窗口），这里把它变成「打开主窗口」。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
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
        menu.addItem(withTitle: "打开 Cowbell", action: #selector(showMainWindow), keyEquivalent: "").target = self
        menu.addItem(withTitle: "显示菜单栏面板", action: #selector(showPanel), keyEquivalent: "").target = self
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

    /// 菜单栏状态点。菜单栏按钮是 layer-backed 的，lockFocus 拿到的是
    /// NSCGImageSnapshotRep，在部分系统上画不出像素（表现为「图标不显示」），
    /// 所以这里显式用 NSBitmapImageRep 光栅化，2x 采样保证 Retina 下清晰。
    static func dotImage(color: NSColor) -> NSImage {
        let point = NSSize(width: 14, height: 14)
        let scale: CGFloat = 2
        let px = Int(point.width * scale)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else {
            let fallback = NSImage(size: point)
            fallback.isTemplate = false
            return fallback
        }
        rep.size = point

        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            ctx.shouldAntialias = true
            color.setFill()
            let inset: CGFloat = 2
            NSBezierPath(ovalIn: NSRect(x: inset, y: inset,
                                       width: point.width - inset * 2,
                                       height: point.height - inset * 2)).fill()
            ctx.flushGraphics()
        }
        NSGraphicsContext.restoreGraphicsState()

        let image = NSImage(size: point)
        image.addRepresentation(rep)
        image.isTemplate = false
        image.accessibilityDescription = "Cowbell 状态"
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
