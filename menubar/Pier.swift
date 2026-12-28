// Pier 菜单栏面板
//
// 单文件 AppKit + SwiftUI，由 bin/build-menubar.sh 用 swiftc 直接编译（无需 Xcode 工程）。
//
//   状态圆点  —— NSStatusItem 常驻，15s 轮询 /healthz，颜色表示 未响应/凭据异常/即将到期/正常
//   面板      —— NSPopover + NSHostingView，简洁风格：单一强调色、低饱和卡片、等宽数字
//   数据      —— /healthz（免鉴权）+ /admin/stats（Bearer，读 ~/.config/pier/api-key）
//
// 路径与服务端、launch.sh、install-daemon.sh 保持一致；改这里要同步改那三处。

import AppKit
import SwiftUI

// MARK: - 路径与常量

// PIER_URL 是本服务的地址覆盖开关。COWELL_URL / COWBELL_URL 是历史拼写，保留兼容。
let bridgeURL = ProcessInfo.processInfo.environment["PIER_URL"]
    ?? ProcessInfo.processInfo.environment["CAIRN_URL"]
    ?? ProcessInfo.processInfo.environment["COWBELL_URL"]
    ?? ProcessInfo.processInfo.environment["COWELL_URL"]
    ?? "http://127.0.0.1:8642"

/// 引导态窗口尺寸（ui-flow §2 定稿值）。v1.4.0 误写成 560×560，与设计稿 560×520 不一致。
let onboardSize = NSSize(width: 560, height: 520)

/// 历史配置目录依次是 ~/.config/cowbell → ~/.config/cairn → ~/.config/pier。
/// 改名后在新目录首次运行前把旧目录整体搬过来，api-key / install-id /
/// safe-storage.key / stopped 标记 / 请求历史都不用用户重配。
func migrateLegacyConfigIfNeeded() {
    let fm = FileManager.default
    let home = NSHomeDirectory()
    let target = home + "/.config/pier"
    guard !fm.fileExists(atPath: target) else { return }
    for old in [home + "/.config/cowbell", home + "/.config/cairn"] {
        guard fm.fileExists(atPath: old) else { continue }
        do {
            try fm.createDirectory(atPath: home + "/.config", withIntermediateDirectories: true)
            try fm.moveItem(atPath: old, toPath: target)
            return
        } catch {
            // 迁移失败不致命：调用方会按「没有配置」处理，用户重新生成密钥即可
        }
    }
}

let confDir = NSHomeDirectory() + "/.config/pier"
let apiKeyPath = confDir + "/api-key"
// 与 lib/codex-wire.mjs 共用查找顺序。只检查可执行文件，登录交给官方客户端。
enum CodexClient {
    static var nodeDir: String {
        let path = (try? String(contentsOfFile: confDir + "/node-path", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return path.hasPrefix("/") ? (path as NSString).deletingLastPathComponent : "/usr/local/bin"
    }
    static var binDirs: [String] { ["/opt/homebrew/bin", "/usr/local/bin", nodeDir] }
    static var path: String? {
        let bundled = ["/Applications", NSHomeDirectory() + "/Applications"].flatMap { root -> [String] in
            let dir = root + "/ChatGPT.app/Contents/Resources/codex-cli"
            return [dir + "/bin/codex", dir + "/CodexCLI.app/Contents/MacOS/codex"]
        }
        let candidates = bundled + [confDir + "/tools/node_modules/.bin/codex", "/opt/homebrew/bin/codex",
                          "/usr/local/bin/codex", "/Applications/Codex.app/Contents/Resources/codex",
                          NSHomeDirectory() + "/Applications/Codex.app/Contents/Resources/codex", nodeDir + "/codex"]
        return candidates.first(where: FileManager.default.isExecutableFile(atPath:))
    }
}
/// 日志放 ~/Library/Logs/Pier/（重启、/tmp 清理都不丢）。
let logsDir = NSHomeDirectory() + "/Library/Logs/Pier"
let logPath = logsDir + "/pier.out.log"
let errLogPath = logsDir + "/pier.err.log"

/// 一个已桥接智能体对应一个独立桥接服务：独立进程、独立端口、独立 launchd 任务。
/// 因此停止其中一个不会影响其他智能体的桥接。
struct BridgeServiceSpec: Equatable {
    let id: String
    let name: String
    let port: Int
    let label: String
    var baseURL: String { "http://127.0.0.1:\(port)" }
}

enum BridgeServices {
    static let all: [BridgeServiceSpec] = [
        BridgeServiceSpec(id: "teleagent", name: "TeleAgent", port: 8642,
                          label: "com.hu.pier.teleagent"),
        BridgeServiceSpec(id: "workbuddy", name: "WorkBuddy", port: 8643,
                          label: "com.hu.pier.workbuddy"),
        BridgeServiceSpec(id: "chatgpt", name: "ChatGPT", port: 8644,
                          label: "com.hu.pier.chatgpt"),
    ]
    static func spec(for id: String) -> BridgeServiceSpec? { all.first { $0.id == id } }
}

// MARK: - 数据模型

struct Health: Equatable {
    var reachable = false
    var ok = false
    var source = "—"
    var expiresAtMs: Double = 0
    /// 当前服务正在桥接的智能体（来自 /healthz 的 provider 字段）
    var provider = "teleagent"
    var credentialError: String?
    var configured: Bool?
    var verification: String?
    var conflict = false

    var expiresInDays: Double? {
        guard expiresAtMs > 0 else { return nil }
        return (expiresAtMs - Date().timeIntervalSince1970 * 1000) / 86_400_000
    }
}

struct RequestEntry: Decodable, Identifiable {
    let at: Double
    /// 发起这次调用的智能体/提供方。未来多智能体桥接后用来区分来源；
    /// 老记录没有这个字段时解码为 nil，界面回退成当前桥接的智能体名。
    let provider: String?
    let model: String
    let stream: Bool?
    let status: Int
    let ms: Double
    let error: String?
    /// 点开某条记录时展示的请求摘要（messages 等）。
    let request: RequestDetail?
    /// 失败时可能是 `{ "error": "..." }`。
    let response: ResponseDetail?

    var failed: Bool { status >= 400 }
    var date: Date { Date(timeIntervalSince1970: at / 1000) }
    /// 同一毫秒内的两条请求极少出现，再加上模型名做稳定 id。
    var id: String { "\(provider ?? "")-\(Int(at))-\(model)-\(status)" }

    struct RequestDetail: Decodable {
        let model: String?
        let stream: Bool?
        let messages: [Message]?
        let max_tokens: Int?
        let temperature: Double?

        struct Message: Decodable {
            let role: String
            let content: String
        }
    }

    struct ResponseDetail: Decodable {
        let content: String?
        let reasoning: String?
        let error: String?
        let usage: Usage?

        struct Usage: Decodable {
            let prompt_tokens: Int?
            let completion_tokens: Int?
            let total_tokens: Int?
        }
    }
}

struct BridgeStats: Decodable {
    struct WireModel: Decodable {
        let id: String
        let display_name: String?
    }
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
        let error: String?
        let configured: Bool?
        let verification: String?
    }

    let provider: String?
    let models_error: String?
    let models_source: String?
    let started_at: Double
    let uptime_ms: Double
    let requests: Requests
    let recent: [RequestEntry]
    let rate: Rate
    let default_model: String
    let api_key: String
    let credential: Credential
    /// 当前 provider 实际可用的模型（OpenAI /v1/models 格式），可选兼容老服务
    let models: [WireModel]?
}

// MARK: - 引导流程（首次启动）

/// 引导页面的四个阶段：空态 → 扫描 → 结果 → 暴露配置
enum OnboardStage: String {
    case empty, scanning, results, config
}

/// 数据加载四态。用来把「还没读」「正在读」「读到了」「读失败」区分开，
/// 避免用一个 nil 同时表示四种情况（旧版请求页就是这样只剩一行「读取中…」）。
enum LoadPhase {
    case idle, loading, ready, failed
}

/// 本机扫描到的一个智能体。扫描只做只读探测（应用包 / 配置目录是否存在），不联网、不读密钥。
struct AgentFinding: Identifiable, Equatable {
    let id: String
    let name: String
    let detail: String
    let symbol: String
    let present: Bool
    /// 已登录状态，只在能可靠判断时给出（看凭据标记文件是否存在）
    let login: String?
    /// 能走完暴露配置、在本机桥接出一个 OpenAI 兼容 API 的智能体。
    /// 表示有适配器，不代表服务已经启动或凭据已经通过验证。
    let bridged: Bool
    /// 一行说明这个智能体在桥接体系里的位置（能力强弱 / 适配进度）。
    let blurb: String

    /// 适配状态文案：列出给「本机发现的智能体」时一眼分清已接入 / 适配中 / 仅识别。
    var bridgeStatusText: String {
        bridged ? "可配置" : (blurb.contains("适配中") ? "适配中" : "仅识别")
    }

    var pillText: String { login ?? "已安装" }

    /// 登录态的语气：已登录是最轻的常驻状态，未登录需要动手，未知保持中性。
    var pillEmphasis: Emphasis {
        switch login {
        case "已登录": return .quiet
        case "未登录": return .strong
        default: return .normal
        }
    }

    /// 与 pillEmphasis 配套的形状，补上无彩色时的辨识度
    var pillSymbol: String? {
        switch login {
        case "已登录": return "checkmark"
        case "未登录": return "exclamationmark"
        default: return nil
        }
    }
}

/// 一个探测项：多条路径任一存在即视为已安装。
/// 扫描一律只读：只看应用包 / 配置目录是否存在，不解析任何凭据内容、不联网。
struct AgentProbe {
    let id: String
    let name: String
    let symbol: String
    /// 命中其中任一条即视为已安装（应用包或配置目录）
    let paths: [String]
    let caption: String
    /// 已经实现桥接、可以在本机暴露 OpenAI 兼容 API
    let bridged: Bool
    /// 判断登录态用的只读标记文件；只看存在与否，不解析内容
    let loginMarker: String?
    /// 这一项在桥接体系里的定位（已接入 / 适配中 / 仅识别）
    let blurb: String
    /// 是否在发现列表里展示。false = 只作为「未安装」提示，不冒充本机结果。
    var detectable = true

    func detect() -> AgentFinding? {
        let fm = FileManager.default
        // 没有安装 Codex 也保留原地安装入口。
        if id == "chatgpt" {
            let client = CodexClient.path
            return AgentFinding(id: id, name: name, detail: client ?? "可在详情页安装官方 Codex 客户端", symbol: symbol,
                                present: client != nil, login: client == nil ? "待安装" : "已安装 Codex",
                                bridged: bridged, blurb: blurb)
        }
        guard detectable, let hit = paths.first(where: { fm.fileExists(atPath: $0) }) else { return nil }
        var login: String? = nil
        if let marker = loginMarker {
            login = fm.fileExists(atPath: marker) ? "发现配置" : "未发现配置"
        }
        return AgentFinding(id: id, name: name, detail: hit, symbol: symbol,
                            present: true, login: login, bridged: bridged, blurb: blurb)
    }
}

enum AgentCatalog {
    static let home = NSHomeDirectory()

    /// 只列真实会装在本机的智能体；顺序即扫描顺序，已经接进来的放最前。
    /// `bridged=false` 的项也会出现在扫描结果里，但分成「适配中」和「仅识别」两档，
    /// 让用户清楚这个 app 的定位是**桥接服务**、会持续接入更多智能体。
    static let probes: [AgentProbe] = [
        AgentProbe(id: "teleagent", name: "TeleAgent", symbol: "bolt.horizontal.circle",
                   paths: ["/Applications/TeleAgent.app", home + "/Applications/TeleAgent.app"],
                   caption: "正在检查 TeleAgent…",
                   bridged: true, loginMarker: home + "/.dsh/.credentials.yaml",
                   blurb: "星辰超级智能体 · 可配置本机 API"),
        AgentProbe(id: "workbuddy", name: "WorkBuddy", symbol: "sparkles.rectangle.stack",
                   paths: ["/Applications/WorkBuddy.app", home + "/Applications/WorkBuddy.app",
                           home + "/.workbuddy", home + "/.dsh/workbuddy-vault"],
                   caption: "正在检查 WorkBuddy…",
                   bridged: true, loginMarker: home + "/.dsh/workbuddy-vault",
                   blurb: "腾讯 WorkBuddy · 可配置本机 API"),
        AgentProbe(id: "chatgpt", name: "ChatGPT", symbol: "bubble.left.and.bubble.right",
                   paths: [], caption: "正在检查 Codex 客户端…",
                   bridged: true, loginMarker: nil,
                   blurb: "通过 Codex 使用 ChatGPT 账号，已登录即可直接启动"),
        AgentProbe(id: "deepseek-harness", name: "DeepSeek Harness", symbol: "brain",
                   paths: ["/Applications/DeepSeek Harness.app", home + "/Applications/DeepSeek Harness.app",
                           home + "/.dsh"],
                   caption: "正在检查 DeepSeek Harness…",
                   bridged: false, loginMarker: home + "/.dsh/profiles",
                   blurb: "DeepSeek Harness · 桥接适配中，即将支持"),
        AgentProbe(id: "claude-code", name: "Claude Code", symbol: "terminal",
                   paths: [home + "/.claude"],
                   caption: "正在检查命令行智能体…",
                   bridged: false, loginMarker: nil,
                   blurb: "Anthropic Claude Code · 仅识别，暂不在接入计划内"),
        AgentProbe(id: "codex", name: "Codex CLI", symbol: "terminal",
                   paths: [home + "/.codex"],
                   caption: "正在检查命令行智能体…",
                   bridged: false, loginMarker: nil,
                   blurb: "OpenAI Codex CLI · 仅识别，暂不在接入计划内"),
        AgentProbe(id: "claude", name: "Claude", symbol: "sparkles",
                   paths: ["/Applications/Claude.app"],
                   caption: "正在检查客户端应用…",
                   bridged: false, loginMarker: nil,
                   blurb: "Claude 桌面端 · 仅识别，暂不在接入计划内"),
        AgentProbe(id: "cursor", name: "Cursor", symbol: "cursorarrow.rays",
                   paths: ["/Applications/Cursor.app"],
                   caption: "正在检查编辑器…",
                   bridged: false, loginMarker: nil,
                   blurb: "Cursor 编辑器 · 仅识别，暂不在接入计划内"),
        AgentProbe(id: "vscode", name: "VS Code", symbol: "chevron.left.forwardslash.chevron.right",
                   paths: ["/Applications/Visual Studio Code.app"],
                   caption: "正在检查编辑器…",
                   bridged: false, loginMarker: nil,
                   blurb: "VS Code 编辑器 · 仅识别，暂不在接入计划内"),
        AgentProbe(id: "gemini", name: "Gemini CLI", symbol: "terminal",
                   paths: [home + "/.gemini"],
                   caption: "正在检查命令行智能体…",
                   bridged: false, loginMarker: nil,
                   blurb: "Google Gemini CLI · 仅识别，暂不在接入计划内"),
    ]

    /// 未安装、但属于「即将支持」的对照项（灰行提示，不与真实发现混淆）
    static var suggestions: [AgentProbe] {
        probes.filter { $0.blurb.contains("适配中") }
    }

    /// 尚未安装、仅作能力预告的第三方客户端（不进入扫描结果）
    static var recognitionSuggestions: [AgentProbe] {
        probes.filter { !$0.blurb.contains("适配中") && !$0.bridged }
    }
}

// MARK: - 模型（视图状态 + 全部动作）

final class BridgeModel: ObservableObject {
    // 每个已桥接智能体一份独立状态（各自端口、各自服务进程）。
    @Published var healthByAgent: [String: Health] = [:]
    @Published var statsByAgent: [String: BridgeStats] = [:]
    @Published var statsPhaseByAgent: [String: LoadPhase] = [:]

    /// 面板与菜单栏图标跟随的「聚焦」智能体。
    @Published var focusedAgentID = "teleagent"
    @Published var serviceErrors: [String: String] = [:]
    @Published var transitioning: Set<String> = []
    @Published var accountProgress: String?
    private var accountProcess: Process?
    private var generation: [String: Int] = [:]

    /// 便捷入口：聚焦 agent 的状态。
    var health: Health { healthByAgent[focusedAgentID] ?? Health() }
    var stats: BridgeStats? { statsByAgent[focusedAgentID] }
    var statsPhase: LoadPhase { statsPhaseByAgent[focusedAgentID] ?? .idle }

    func health(for id: String) -> Health { healthByAgent[id] ?? Health() }
    func stats(for id: String) -> BridgeStats? { statsByAgent[id] }
    func statsPhase(for id: String) -> LoadPhase { statsPhaseByAgent[id] ?? .idle }
    @Published var keyMask = "—"
    @Published var keyExists = false
    @Published var notice: String?
    /// 窗口应用当前选中的侧边栏页面
    @Published var page = Page.agents

    /// 「模型」页每个智能体的清单是否展开（默认收起）。
    /// 项目不能用 @State（CLT 的 swiftc 缺 SwiftUIMacros），所以状态放在这里。
    @Published var expandedModels: Set<String> =
        ProcessInfo.processInfo.environment["PIER_MODELS_EXPANDED"] == "1"
            ? Set(BridgeServices.all.map(\.id)) : []

    func toggleModels(_ id: String) {
        if expandedModels.contains(id) { expandedModels.remove(id) }
        else { expandedModels.insert(id) }
    }

    /// 请求页当前展开详情的那一条记录 id；nil = 都收起。
    @Published var expandedRequestID: String?

    func toggleRequest(_ id: String) {
        expandedRequestID = expandedRequestID == id ? nil : id
    }

    /// 请求页用的聚合列表（与 MainView.mergedRecent 同一口径），供快照钩子定位记录。
    func allRecentEntries() -> [RequestEntry] {
        var all: [RequestEntry] = []
        for spec in BridgeServices.all {
            if let st = stats(for: spec.id) { all.append(contentsOf: st.recent) }
        }
        return all.sorted { $0.at > $1.at }
    }

    // ---------------------------------------------------------- 智能体页探测

    /// 就绪态「智能体」页的探测结果。和引导扫描用的是同一套只读探测，
    /// 但状态独立存放，避免打开页面就把引导流程的状态搅乱。
    @Published var agentFindings: [AgentFinding] = []
    @Published var agentScanning = false
    @Published var agentScanned = false
    @Published var agentScanError: String?
    /// 扫描过程中逐项推进的文案与命中项，驱动一个真正的「扫描状态页」：
    /// 点「重新扫描」后先进入 scanning 态，命中项即时追加，结束后才切到结果列表。
    @Published var agentScanCaption = ""
    @Published var agentScanProgress: Double = 0
    /// 「智能体」页当前展开的详情（agent id）。nil = 显示列表。
    /// 只有支持桥接的智能体能进入详情页。
    @Published var agentDetailID: String?

    // ---------------------------------------------------------- 引导流程状态

    @Published var onboarding = false
    @Published var onStage = OnboardStage.empty
    @Published var findings: [AgentFinding] = []
    @Published var scanning = false
    @Published var scanFailed = false
    @Published var scanErrorText = ""
    @Published var scanCaption = ""
    @Published var selectedAgentID: String?
    @Published var copiedTag: String?
    @Published var finishing = false
    @Published var finishError: String?
    @Published var showExample = false
    @Published var manualMode = false

    /// 是否在 Dock 显示图标。默认 true：普通用户装完就该能在 Dock 里找到它。
    /// 想让它只在菜单栏里待着，可以在「设置」页关掉（改成 .accessory，纯菜单栏 app）。
    @Published var showInDock: Bool {
        didSet {
            UserDefaults.standard.set(showInDock, forKey: Self.dockDefaultsKey)
            onDockPreferenceChange?(showInDock)
        }
    }

    static let dockDefaultsKey = "pier.showInDock"

    /// AppKit 侧注册：偏好变化时切 activationPolicy
    var onDockPreferenceChange: ((Bool) -> Void)?

    /// 窗口壳需要跟着引导态切换尺寸：SwiftUI 这边只报告状态，尺寸由 AppDelegate 处理。
    var onModeChange: (() -> Void)?

    /// 圆点颜色由健康状态驱动；AppDelegate 注册回调。
    var onHealthChange: ((Health) -> Void)?

    // ---------------------------------------------------------- 数据刷新

    func refresh(refreshStats: Bool) {
        refreshKeyInfo()
        for spec in BridgeServices.all where !transitioning.contains(spec.id) {
            fetchHealth(for: spec) { [weak self] health in
                if refreshStats && health.reachable { self?.fetchStats(for: spec) }
            }
        }
    }

    /// 就绪态页面的扫描入口：进入真正的扫描状态页，逐项探测并实时追加命中项。
    /// 只读存在性探测，不读凭据内容、不发网络请求。
    func scanAgents() {
        guard !agentScanning else { return }
        agentScanning = true
        agentScanned = false
        agentScanError = nil
        agentFindings = []
        agentScanCaption = "正在准备扫描…"
        agentScanProgress = 0
        closeAgentDetail()

        let probes = AgentCatalog.probes
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                _ = try FileManager.default.contentsOfDirectory(atPath: NSHomeDirectory())
            } catch {
                let text = error.localizedDescription
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.agentScanning = false
                    self.agentScanError = text
                    self.agentScanCaption = ""
                }
                return
            }
            for (index, probe) in probes.enumerated() {
                // 让扫描状态真正可见：每项之间有短暂停顿，命中项逐条追加
                Thread.sleep(forTimeInterval: 0.12)
                let found = probe.detect()
                DispatchQueue.main.async {
                    guard let self, self.agentScanning else { return }
                    self.agentScanCaption = probe.caption
                    self.agentScanProgress = Double(index + 1) / Double(probes.count)
                    if let found, !self.agentFindings.contains(where: { $0.id == found.id }) {
                        self.agentFindings.append(found)
                    }
                    if index == probes.count - 1 { self.finishAgentScan() }
                }
            }
        }
    }

    /// 扫描结束：关闭扫描页，落到结果页。
    func finishAgentScan() {
        agentScanning = false
        agentScanned = true
        agentScanCaption = ""
        agentScanProgress = 1
    }

    func cancelAgentScan() {
        agentScanning = false
        agentScanCaption = ""
        agentScanProgress = 0
        // 已命中的结果保留，回到上一次的结果（若还没有结果则按空态处理）
        agentScanned = !agentFindings.isEmpty
    }

    var bridgedAgents: [AgentFinding] { agentFindings.filter { $0.bridged } }

    /// 当前「聚焦」的已桥接智能体（凭据 / 模型 / 请求页跟随它）。
    var activeAgent: AgentFinding? {
        agentFindings.first { $0.id == focusedAgentID } ?? bridgedAgents.first
    }

    /// 聚焦智能体的服务规格
    /// 面板按「这个智能体」显示：若聚焦的那个没运行、但另一个在运行（或曾开着），
    /// 面板就跟随在运行的那个，避免出现「WorkBuddy 开着，面板还说服务未运行」。
    var panelAgentID: String {
        if health(for: focusedAgentID).reachable { return focusedAgentID }
        if let running = BridgeServices.all.first(where: { health(for: $0.id).reachable }) {
            return running.id
        }
        return focusedAgentID
    }

    var panelHealth: Health { health(for: panelAgentID) }
    var panelStats: BridgeStats? { stats(for: panelAgentID) }
    var panelStatsPhase: LoadPhase { statsPhase(for: panelAgentID) }
    var panelSpec: BridgeServiceSpec? { BridgeServices.spec(for: panelAgentID) }
    var panelBaseURL: String { panelSpec?.baseURL ?? bridgeURL }

    /// 菜单栏图标用的聚合状态：任一桥接服务在运行就算「运行中」；
    /// 都没运行时退回聚焦智能体的状态（显示未运行）。
    /// 之前图标跟随 focusedAgentID，于是 WorkBuddy 开着、TeleAgent 停着时
    /// 图标仍画斜杠，看起来像「什么都没启动」。
    var iconHealth: Health {
        if let running = BridgeServices.all.first(where: { health(for: $0.id).reachable }) {
            return health(for: running.id)
        }
        return health(for: focusedAgentID)
    }

    var focusedSpec: BridgeServiceSpec? { BridgeServices.spec(for: focusedAgentID) }

    /// 聚焦智能体的服务地址
    var focusedBaseURL: String { focusedSpec?.baseURL ?? bridgeURL }

    /// 切换聚焦智能体（只影响界面展示，不启停任何服务）
    func focus(_ id: String) {
        guard BridgeServices.spec(for: id) != nil else { return }
        focusedAgentID = id
        onHealthChange?(iconHealth)
    }

    /// 检测到、但桥接适配还在进行中的智能体（WorkBuddy / DeepSeek Harness）
    var pendingAgents: [AgentFinding] {
        agentFindings.filter { !$0.bridged && $0.blurb.contains("适配中") }
    }

    /// 列表里被点开的那一个（详情页的数据来源）
    var agentDetail: AgentFinding? {
        guard let id = agentDetailID else { return nil }
        return agentFindings.first { $0.id == id }
    }

    /// 点列表行：能接入的直接进配置页；不能接入的给一句解释，不跳空页。
    func openAgent(_ agent: AgentFinding) {
        guard agent.bridged else {
            flash("\(agent.name) 目前只能识别，暂不支持暴露为 API")
            return
        }
        agentDetailID = agent.id
        // 打开某个智能体的详情时，同时把凭据/模型/请求页聚焦到它
        focus(agent.id)
    }

    func closeAgentDetail() {
        agentDetailID = nil
    }

    /// 从设置页等处跳到某个智能体的详情页（服务操作的唯一归属地）。
    func showAgentDetail(_ id: String) {
        page = .agents
        focus(id)
        if agentFindings.isEmpty {
            agentFindings = AgentCatalog.probes.compactMap { $0.detect() }
            agentScanned = true
        }
        if let agent = agentFindings.first(where: { $0.id == id }), agent.bridged {
            agentDetailID = id
        }
    }

    var agentSummaryText: String {
        guard agentScanned else { return "尚未扫描本机智能体" }
        if agentFindings.isEmpty { return "本机未检测到智能体" }
        var parts = ["本机发现 \(agentFindings.filter(\.present).count) 个", "可配置 \(bridgedAgents.count) 个"]
        if !pendingAgents.isEmpty { parts.append("适配中 \(pendingAgents.count) 个") }
        return parts.joined(separator: " · ")
    }

    init() {
        let stored = UserDefaults.standard.object(forKey: Self.dockDefaultsKey) as? Bool
        showInDock = stored ?? true
        if let installed = BridgeServices.all.first(where: { FileManager.default.fileExists(atPath: plistPath(for: $0)) }) {
            focusedAgentID = installed.id
        }
    }

    /// 探测某个智能体自己的服务端口。
    private func fetchHealth(for spec: BridgeServiceSpec, then: ((Health) -> Void)? = nil) {
        generation[spec.id, default: 0] += 1
        let version = generation[spec.id]
        guard let url = URL(string: spec.baseURL + "/healthz") else { return }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = spec.id == "chatgpt" ? 6 : 3
        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            var h = Health()
            h.provider = spec.id
            h.conflict = response != nil
            if let http = response as? HTTPURLResponse, http.statusCode == 200,
               let data, let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               obj["provider"] as? String == spec.id, obj["status"] as? String == "ok",
               obj["api"] as? String == "openai-compatible" {
                h.conflict = false
                h.reachable = true
                h.ok = false
                h.provider = (obj["provider"] as? String) ?? spec.id
                if let cred = obj["credential"] as? [String: Any] {
                    h.source = (cred["source"] as? String) ?? "未知"
                    h.expiresAtMs = (cred["expires_at"] as? NSNumber)?.doubleValue ?? 0
                    h.ok = cred["ok"] as? Bool == true
                    h.credentialError = cred["error"] as? String
                    h.configured = cred["configured"] as? Bool
                    h.verification = cred["verification"] as? String
                }
                if h.source.isEmpty { h.source = "未知"; h.ok = false }
            }
            DispatchQueue.main.async {
                guard let self, self.generation[spec.id] == version else { return }
                self.healthByAgent[spec.id] = h
                if !h.reachable || (spec.id == "chatgpt" && !h.ok && self.statsByAgent[spec.id]?.credential.ok == true) {
                    self.statsByAgent[spec.id] = nil
                    self.statsPhaseByAgent[spec.id] = .idle
                }
                self.onHealthChange?(self.iconHealth)
                then?(h)
            }
        }.resume()
    }

    /// 读取某个智能体服务的运行统计（各自端口，共用同一份本机 API Key）。
    private func fetchStats(for spec: BridgeServiceSpec) {
        let version = generation[spec.id]
        guard health(for: spec.id).reachable, let key = readAPIKey(), isPlausibleAPIKey(key),
              let url = URL(string: spec.baseURL + "/admin/stats") else {
            statsByAgent[spec.id] = nil
            statsPhaseByAgent[spec.id] = keyExists ? .failed : .idle
            return
        }
        if statsByAgent[spec.id] == nil { statsPhaseByAgent[spec.id] = .loading }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = spec.id == "chatgpt" ? 18 : 3
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            guard let data, let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let decoded = try? JSONDecoder().decode(BridgeStats.self, from: data), decoded.provider == spec.id else {
                DispatchQueue.main.async {
                    guard self?.generation[spec.id] == version else { return }
                    // 读不到统计（多半是服务已停）就清掉旧数据，绝不留下过期的模型清单
                    self?.statsByAgent[spec.id] = nil
                    self?.statsPhaseByAgent[spec.id] = .failed
                }
                return
            }
            DispatchQueue.main.async {
                guard let self else { return }
                // 只在这期间服务仍然可达时才接受数据：避免停止前发出的请求
                // 在停止后才回来，把刚清掉的旧统计又写回去。
                guard self.generation[spec.id] == version, self.healthByAgent[spec.id]?.reachable == true else { return }
                if spec.id == "chatgpt" {
                    var health = self.health(for: spec.id)
                    health.ok = decoded.credential.ok == true
                    health.configured = decoded.credential.configured
                    health.verification = decoded.credential.verification
                    health.credentialError = decoded.credential.error
                    health.source = decoded.credential.source ?? "—"
                    self.healthByAgent[spec.id] = health
                    self.onHealthChange?(self.iconHealth)
                }
                self.statsByAgent[spec.id] = decoded
                self.statsPhaseByAgent[spec.id] = .ready
            }
        }.resume()
    }

    private func refreshKeyInfo() {
        guard let key = readAPIKey() else {
            keyExists = false
            keyMask = "未找到 api-key 文件"
            return
        }
        // 文件里必须是「一行为止的本机密钥」。历史上曾经有版本把上游 OAuth
        // JSON 误写进来（2046 字节、以 `{` 开头），那种内容当 Bearer 必然 401。
        // 这里检测到就自动重写成真正的随机密钥，并提示用户重新复制。
        if !isValidAPIKey(key) {
            let fresh = randomHex(24)
            if (try? writeSecret(fresh)) != nil {
                keyExists = true
                keyMask = mask(fresh)
                restartAllServices()
                flash("检测到本机密钥内容异常，已自动重新生成，请重新复制")
                return
            }
            keyExists = false
            keyMask = "密钥文件格式异常，请点「重新生成」"
            return
        }
        keyExists = true
        keyMask = mask(key)
    }

    /// 合法本机密钥：单行、无空白、不含 JSON 结构字符、长度合理。
    /// 只做「拒绝明显错误内容」的粗校验，不限制具体字符集（历史密钥是 hex）。
    private func isValidAPIKey(_ key: String) -> Bool {
        if key.isEmpty || key.count < 16 || key.count > 128 { return false }
        if key.contains("\n") || key.contains(" ") || key.contains("\t") { return false }
        for ch in ["{", "}", "\"", ":"] where key.contains(ch) { return false }
        return true
    }

    /// 密钥换了，所有在跑的服务都要重启才会用新值。
    private func restartAllServices() {
        for spec in BridgeServices.all where health(for: spec.id).reachable {
            restartService(for: spec.id)
        }
    }

    // ---------------------------------------------------------- 动作

    /// 某个智能体的 API 地址；未指定时用聚焦 agent。
    func baseURL(for id: String? = nil) -> String {
        let agentID = id ?? focusedAgentID
        return (BridgeServices.spec(for: agentID)?.baseURL ?? bridgeURL)
    }

    func copyBaseURL() { copyBaseURL(for: focusedAgentID) }

    func copyBaseURL(for id: String) {
        setPasteboard(baseURL(for: id) + "/v1", notice: "Base URL 已复制")
    }

    /// 按 agent 复制（供详情页的图标按钮使用）。
    func copyBaseURLTagged(_ tag: String, agentID: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(baseURL(for: agentID) + "/v1", forType: .string)
        markCopied(tag)
    }

    func copyAPIKey() {
        guard let key = readAPIKey() else {
            flash("未找到 \(apiKeyPath)")
            return
        }
        guard isPlausibleAPIKey(key) else {
            flash("密钥文件内容异常，请先点「重新生成」")
            return
        }
        setPasteboard(key, notice: "API Key 已复制")
    }

    func copyFullConfig() { copyFullConfig(for: focusedAgentID) }

    /// 复制某个智能体的完整接入配置（地址跟着它自己的端口与模型）。
    func copyFullConfig(for id: String) {
        guard let defaultModel = stats(for: id)?.default_model, !defaultModel.isEmpty,
              let key = readAPIKey(), isPlausibleAPIKey(key) else {
            flash("请先启动服务并读取本机配置")
            return
        }
        let modelLine = "Model:    \(defaultModel)"
        var lines = [
            "Base URL: \(baseURL(for: id))/v1",
            modelLine,
        ]
        lines.append("API Key:  \(key)")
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
        restartAllServices()
        flash("已更新本机密钥，正在刷新运行中的服务")
    }

    // 授权由 Codex 自己在浏览器完成。Pier 不处理登录口令或回调地址。
    func prepareChatGPT(install: Bool) {
        guard accountProcess == nil, !transitioning.contains("chatgpt") else { return }
        let task = Process()
        let executable: String
        if install {
            guard let npm = CodexClient.binDirs.map({ $0 + "/npm" }).first(where: FileManager.default.isExecutableFile(atPath:)) else {
                serviceErrors["chatgpt"] = "未找到 npm，请安装包含 npm 的 Node.js 后重试。"
                return
            }
            executable = npm
            task.arguments = ["install", "--no-audit", "--no-fund", "--prefix", confDir + "/tools", "@openai/codex@0.178.0"]
        } else {
            guard let client = CodexClient.path else { prepareChatGPT(install: true); return }
            if health(for: "chatgpt").verification == "wrong_login" {
                let alert = NSAlert()
                alert.messageText = "切换 Codex 的登录方式？"
                alert.informativeText = "登录后，其他使用此 Codex 客户端的应用也会使用新账号。"
                alert.addButton(withTitle: "登录 ChatGPT")
                alert.addButton(withTitle: "取消")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
            executable = client
            task.arguments = ["login"]
        }
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = ([CodexClient.nodeDir] + CodexClient.binDirs + ["/usr/bin", "/bin"]).joined(separator: ":")
        for name in ["OPENAI_API_KEY", "CODEX_API_KEY", "BRIDGE_API_KEY"] { env.removeValue(forKey: name) }
        task.environment = env
        task.executableURL = URL(fileURLWithPath: executable)
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        task.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async {
                guard let self, self.accountProcess === finished else { return }
                self.accountProcess = nil
                self.accountProgress = nil
                guard finished.terminationStatus == 0, CodexClient.path != nil else {
                    self.serviceErrors["chatgpt"] = install
                        ? "未能安装 Codex，请检查网络和配置目录权限后重试。"
                        : "未能确认登录，请检查网络并在浏览器中完成授权后重试。"
                    return
                }
                if install, let i = self.agentFindings.firstIndex(where: { $0.id == "chatgpt" }),
                   let found = AgentCatalog.probes.first(where: { $0.id == "chatgpt" })?.detect() {
                    self.agentFindings[i] = found
                }
                if self.health(for: "chatgpt").reachable { self.refreshChatGPT() }
                else { self.startService(for: "chatgpt") }
            }
        }
        serviceErrors["chatgpt"] = nil
        accountProcess = task
        accountProgress = install ? "正在安装 Codex…" : "请在浏览器中完成 ChatGPT 登录…"
        do { try task.run() } catch {
            accountProcess = nil
            accountProgress = nil
            serviceErrors["chatgpt"] = "无法打开客户端，请检查安装和运行权限后重试。"
        }
    }

    func cancelChatGPTSetup() {
        if let task = accountProcess, task.isRunning { task.terminate() }
        accountProcess = nil
        accountProgress = nil
        serviceErrors["chatgpt"] = "已取消。可随时重试。"
    }

    func refreshChatGPT() {
        guard let spec = BridgeServices.spec(for: "chatgpt"), !transitioning.contains(spec.id) else { return }
        serviceErrors[spec.id] = nil
        statsPhaseByAgent[spec.id] = .loading
        statsByAgent[spec.id] = nil
        fetchHealth(for: spec) { [weak self] health in
            if health.reachable { self?.fetchStats(for: spec) }
        }
    }

    func restartService(for id: String) {
        guard let spec = BridgeServices.spec(for: id), !transitioning.contains(id) else { return }
        if id == "chatgpt", accountProcess != nil { return }
        guard health(for: id).reachable else { startService(for: id); return }
        guard launchctl(["kickstart", "-k", "gui/\(getuid())/\(spec.label)"]) else {
            serviceErrors[id] = "无法重启，请检查后台服务是否由 Pier 安装。"
            return
        }
        serviceErrors[id] = nil
        transitioning.insert(id)
        pollServiceHealth(for: spec, attempt: 0)
    }

    /// 兼容旧调用点：重启聚焦的智能体。
    func restartService() { restartService(for: focusedAgentID) }

    // ---------------------------------------------------------- 服务启停（按智能体）

    /// 每个智能体一个 launchd 任务（plist 里配了 KeepAlive）。单纯 kill 会被立刻
    /// 拉起，所以「停止」用 bootout 卸载任务，「启动」用 bootstrap 重新加载。

    private func plistPath(for spec: BridgeServiceSpec) -> String {
        NSHomeDirectory() + "/Library/LaunchAgents/" + spec.label + ".plist"
    }

    /// 用户手动停止过的智能体留一个标记文件；安装脚本与开机自启据此跳过它，
    /// 避免「我明明停了，重装/重启又自己起来了」。
    private var stoppedDir: String { confDir + "/stopped" }
    private func stoppedMarker(for id: String) -> String { stoppedDir + "/" + id }

    /// 直接调用 launchctl；返回是否成功。
    @discardableResult
    private func launchctl(_ args: [String]) -> Bool {
        let task = Process()
        task.launchPath = "/bin/launchctl"
        task.arguments = args
        task.standardOutput = FileHandle.nullDevice
        do {
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func markStopped(_ id: String) {
        try? FileManager.default.createDirectory(atPath: stoppedDir,
                                                 withIntermediateDirectories: true)
        try? "1".write(toFile: stoppedMarker(for: id), atomically: true, encoding: .utf8)
    }

    private func clearStopped(_ id: String) {
        try? FileManager.default.removeItem(atPath: stoppedMarker(for: id))
    }

    /// 停止某一个智能体的桥接服务：只卸载它自己的 launchd 任务。
    func stopService(for id: String, confirm: Bool = true) {
        guard let spec = BridgeServices.spec(for: id), !transitioning.contains(id) else { return }
        if confirm {
            let alert = NSAlert()
            alert.messageText = "停止 \(spec.name) 的桥接服务？"
            alert.informativeText = "停止后 \(spec.baseURL)/v1 不再可用，使用该地址的客户端会断连。其他智能体的桥接不受影响，配置与密钥都会保留。"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "停止服务")
            alert.addButton(withTitle: "取消")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        if id == "chatgpt", accountProcess != nil { cancelChatGPTSetup() }
        // bootout 卸载本次任务；disable 让它跨重启也不再自启（持久化「停止」意图）。
        let domain = "gui/\(getuid())"
        guard launchctl(["bootout", "\(domain)/\(spec.label)"]) else {
            serviceErrors[id] = "无法停止此进程。请确认服务由 Pier 启动，手动启动的进程需在原终端停止。"
            return
        }
        launchctl(["disable", "\(domain)/\(spec.label)"])
        markStopped(id)
        transitioning.insert(id)
        serviceErrors[id] = nil
        pollServiceHealth(for: spec, attempt: 0, starting: false)
    }

    func startService(for id: String) {
        guard let spec = BridgeServices.spec(for: id), !transitioning.contains(id) else { return }
        serviceErrors[id] = nil
        guard FileManager.default.fileExists(atPath: plistPath(for: spec)) else {
            serviceErrors[id] = "没有找到 \(spec.name) 后台服务，请使用当前版本的安装程序更新后重试。"
            return
        }
        if id == "chatgpt" {
            guard accountProcess == nil else { return }
            if CodexClient.path == nil { prepareChatGPT(install: true); return }
        }
        let domain = "gui/\(getuid())"
        let target = "\(domain)/\(spec.label)"
        guard launchctl(["enable", target]),
              launchctl(["print", target]) || launchctl(["bootstrap", domain, plistPath(for: spec)]),
              launchctl(["kickstart", target]) else {
            serviceErrors[id] = "无法启动 \(spec.name)，请检查服务日志或重新安装。"
            return
        }
        clearStopped(id)
        transitioning.insert(id)
        pollServiceHealth(for: spec, attempt: 0)
    }

    private func pollServiceHealth(for spec: BridgeServiceSpec, attempt: Int, starting: Bool = true) {
        fetchHealth(for: spec) { [weak self] h in
            guard let self else { return }
            if h.reachable == starting && !h.conflict {
                self.transitioning.remove(spec.id)
                if starting {
                    self.fetchStats(for: spec)
                    if spec.id == "chatgpt", h.verification == "login_required" {
                        self.prepareChatGPT(install: false)
                        return
                    }
                }
                self.flash("\(spec.name) 本机服务" + (starting ? "已启动" : "已停止"))
            } else if attempt < 5 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    self.pollServiceHealth(for: spec, attempt: attempt + 1, starting: starting)
                }
            } else {
                self.transitioning.remove(spec.id)
                self.serviceErrors[spec.id] = "未能确认服务状态，请检查端口 \(spec.port) 和服务日志后重试。"
            }
        }
    }

    /// 兼容旧调用点。
    func stopService() { stopService(for: focusedAgentID) }
    func startService() { startService(for: focusedAgentID) }

    /// 统计读取失败后的手动重试入口（请求页的「重试」按钮）。
    func retryStats() {
        guard let spec = panelSpec else { return }
        statsPhaseByAgent[spec.id] = .loading
        fetchStats(for: spec)
    }

    /// 开发辅助：给快照钩子灌一份可控的假统计，用来核对「有数据」时表格、
    /// 失败行、耗时列的排版（离屏渲染里没有真实请求，否则永远只能看到空态）。
    /// 只在 PIER_DEMO 环境变量存在时由外壳调用，正常运行不会走这里。
    func seedDemoStats(failing: Bool) {
        let now = Date().timeIntervalSince1970 * 1000

        // 每个智能体灌自己的模型目录与请求记录，这样详情页/请求页的截图
        // 反映的是「这个智能体真实长什么样」，而不是所有 agent 共用一套假数据。
        func seed(_ id: String, models: [(String, String)], defaultModel: String,
                  source: String, label: String, entries: [(Double, String, Bool, Int, Double, String?)]) {
            if failing {
                statsByAgent[id] = nil
                statsPhaseByAgent[id] = .failed
                return
            }
            let modelJson = models.map { m in
                "{\"id\":\"\(m.0)\",\"display_name\":\"\(m.1)\"}"
            }.joined(separator: ",")
            let entryJson = entries.map { e in
                var obj = "{\"at\":\(e.0),\"provider\":\"\(id)\",\"model\":\"\(e.1)\",\"stream\":\(e.2),\"status\":\(e.3),\"ms\":\(e.4)"
                if let err = e.5 { obj += ",\"error\":\"\(err)\"" }
                return obj + "}"
            }.joined(separator: ",")
            let json = """
            {"started_at": \(now - 7400000), "uptime_ms": 7400000,
             "requests": {"total": \(entries.count * 16), "errors": \(entries.filter { $0.3 >= 400 }.count), "pending": 0},
             "rate": {"concurrency": 1, "min_interval_ms": 1500},
             "default_model": "\(defaultModel)", "api_key": "required",
             "credential": {"source": "\(source)", "expires_at": \(now + 518400000), "ok": true},
             "models": [\(modelJson)],
             "recent": [\(entryJson)]}
            """
            if let data = json.data(using: .utf8) {
                do {
                    statsByAgent[id] = try JSONDecoder().decode(BridgeStats.self, from: data)
                    statsPhaseByAgent[id] = .ready
                } catch {
                    print("PIER_DEMO decode failed (\(label)): \(error)")
                    fflush(stdout)
                }
            }
        }

        seed("teleagent",
             models: [("chat-nano", "轻量"), ("chat-lite", "智能"), ("chat-pro", "旗舰")],
             defaultModel: "chat-pro",
             source: "app:token.json", label: "teleagent",
             entries: [
                (now - 42000, "chat-lite", true, 200, 1840, nil),
                (now - 96000, "chat-pro", false, 200, 7420, nil),
                (now - 151000, "chat-pro", true, 200, 1210, nil),
                (now - 264000, "chat-pro", true, 429, 302, "上游限流：请求过于频繁，请降低频率后重试。"),
                (now - 468000, "chat-pro", false, 500, 12100, "upstream HTTP 500 — 网关内部错误，稍后重试。"),
             ])

        seed("workbuddy",
             models: [("auto", "Auto"), ("hy4std", "Hy4"), ("hy4flash-free", "Hy4 flash (免费)"),
                      ("deepseek-v4.1-flash", "DeepSeek-V4.1-Flash"), ("glm-5.3-flash", "GLM-5.3-Flash")],
             defaultModel: "auto",
             source: "vault:workbuddy-vault.json", label: "workbuddy",
             entries: [
                (now - 18000, "auto", true, 200, 2100, nil),
                (now - 63000, "hy4flash-free", false, 200, 980, nil),
                (now - 129000, "auto", true, 200, 1560, nil),
                (now - 355000, "hy4std", false, 200, 4400, nil),
             ])

        // 智能体页也需要有数据才能核对列表排版
        agentFindings = AgentCatalog.probes.compactMap { $0.detect() }
        agentScanned = true
        agentScanning = false
    }

    /// 打开日志。每个智能体的服务有独立日志文件，聚焦哪个就打开哪个；
    /// 都没在运行时退回到公共日志。
    func openLogs(for id: String? = nil) {
        let agentID = id ?? focusedAgentID
        let out = logsDir + "/pier-\(agentID).out.log"
        let err = logsDir + "/pier-\(agentID).err.log"
        // 旧版命名（Cairn 时期 / /tmp）作为兼容回退，首次打开仍能看历史日志
        let oldLogsDir = NSHomeDirectory() + "/Library/Logs/Cairn"
        let legacy = [
            oldLogsDir + "/cairn-\(agentID).err.log",
            oldLogsDir + "/cairn-\(agentID).out.log",
            oldLogsDir + "/cairn.err.log",
            oldLogsDir + "/cairn.out.log",
            "/tmp/cairn-\(agentID).err.log",
            "/tmp/cairn-\(agentID).out.log",
        ]
        // err 日志更能说明「为什么起不来」，优先打开它
        let candidates = [err, out, errLogPath, logPath] + legacy
        let path = candidates.first { FileManager.default.fileExists(atPath: $0) } ?? logsDir
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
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
        focus("teleagent")
        scanCaption = ""
        finishError = nil
        onStage = .config
    }

    func select(_ agent: AgentFinding) {
        guard agent.bridged else {
            flash("\(agent.name) 暂不支持桥接")
            return
        }
        selectedAgentID = agent.id
    }

    var canAdvance: Bool {
        guard let id = selectedAgentID else { return false }
        return BridgeServices.spec(for: id) != nil
    }

    func advanceToConfig() {
        guard canAdvance, let id = selectedAgentID else { return }
        focus(id)
        // 非 TeleAgent 服务统一使用主窗口的详情配置，避免引导绑定到 8642。
        if id != "teleagent" {
            do {
                if readAPIKey() == nil { try writeSecret(randomHex(24)) }
                refreshKeyInfo()
                agentFindings = findings
                agentScanned = true
                onboarding = false
                showAgentDetail(id)
                onModeChange?()
                refresh(refreshStats: true)
            } catch {
                finishError = "无法创建本机密钥，请检查配置目录权限后重试。"
            }
            return
        }
        finishError = nil
        showExample = false
        onStage = .config
    }

    func backFromConfig() {
        finishError = nil
        if manualMode { onStage = .empty } else { onStage = .results }
    }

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
        // 绝不把明显不是密钥的内容（例如误写入的 OAuth JSON）复制出去
        guard isPlausibleAPIKey(key) else {
            finishError = "本机密钥文件内容异常，请先点「重新生成」"
            flash("密钥文件内容异常，已阻止复制")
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
                    self.page = .agents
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

    private func kickstart(label serviceLabel: String) {
        let process = Process()
        process.launchPath = "/bin/launchctl"
        process.arguments = ["kickstart", "-k", "gui/\(getuid())/\(serviceLabel)"]
        do { try process.run() } catch { flash("重启失败：\(error.localizedDescription)") }
    }

    private func kickstart() {
        if let spec = BridgeServices.spec(for: focusedAgentID) { kickstart(label: spec.label) }
    }

    /// API Key 掩码。
    ///
    /// 掩码 = 「真实前缀 + 圆点 + 指纹」。
    ///
    /// 前缀必须取自真实内容而不是硬编码：旧版无论文件里是什么都显示 `cb_`，
    /// 于是当文件里被写进一段 OAuth JSON 时，界面显示 `cb_••••••••XXXX`、用户
    /// 复制出来却是 `{"type":"oauth",...}`，两边完全对不上，排查成本很高。
    /// 现在前缀与真实字节一致，一眼就能看出「界面上显示的和复制到的是同一个」。
    /// 只显示前 3 个字符，后面一律圆点 + 哈希指纹，不泄露可用长度。
    private func mask(_ key: String) -> String {
        let dots = String(repeating: "•", count: 8)
        let prefix = String(key.prefix(3))
        return "\(prefix)\(dots)\(fingerprint(key))"
    }

    /// FNV-1a 的 32 位实现 + 自定义 32 进制字母表（去掉易混的 0/O/1/I）。
    /// 只用于「长得像哪个 key」的辨识，不承担任何安全职责。
    private func fingerprint(_ text: String) -> String {
        let alphabet = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
        var hash: UInt32 = 2_166_136_261
        for byte in text.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        var out = ""
        for _ in 0..<4 {
            out.append(alphabet[Int(hash % UInt32(alphabet.count))])
            hash /= UInt32(alphabet.count)
        }
        return out
    }

    private func randomHex(_ bytes: Int) -> String {
        var buffer = [UInt8](repeating: 0, count: bytes)
        for index in buffer.indices {
            buffer[index] = UInt8.random(in: 0...255)
        }
        return buffer.map { String(format: "%02x", $0) }.joined()
    }

    private func writeSecret(_ value: String, to path: String = apiKeyPath) throws {
        let fm = FileManager.default
        let directory = URL(fileURLWithPath: confDir, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let tmp = directory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: tmp) }
        guard fm.createFile(atPath: tmp.path, contents: Data(value.utf8),
                            attributes: [.posixPermissions: 0o600]),
              rename(tmp.path, path) == 0,
              try String(contentsOfFile: path, encoding: .utf8) == value else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

// MARK: - 设计令牌
//
// 这一节是整个界面的唯一真源（single source of truth）。规则只有四条：
//
//   1. 字号只有三档：标题 13 / 正文 12 / 标注 11。等宽数字 11 只用于「需要纵向
//      对齐的数值、路径、密钥」，不承担文字内容。窗口放大不改字号，只加留白。
//   2. 间距走 4pt 栅格：4 / 8 / 12 / 16 / 24 / 32。面板密度高一档，窗口用大留白。
//   3. 圆角只有两档：卡片 12，控件 6。胶囊永远是胶囊，不算第三档。
//   4. 层次靠「填充」而不是描边/阴影：卡片 4%（悬浮态 6%），控件 6%（按下 12%）。
//      深色模式自动反向，不需要第二套写死的颜色。
//
// 全局只有黑、白、灰：不使用强调色、语义色、渐变或彩色图标。
// 层级与状态靠三件事表达，而不是靠颜色：
//   1. 填充深度（无填充 → 6% → 14% → 反白）
//   2. 字重（regular → semibold）
//   3. 形状（不同的 SF Symbol：对勾 / 时钟 / 三角 / 叉）
// 这样在深色、浅色、以及色盲或灰度截图下都保持同样的信息量。

enum Tok {
    enum Sp {
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 24
        static let xxl: CGFloat = 28
    }

    enum R {
        static let card: CGFloat = 12
        static let control: CGFloat = 6
        /// 骨架条/胶囊内小块的圆角，跟随条高的一半，不算独立档位
        static let bar: CGFloat = 3
    }

    enum F {
        /// 唯一的高层级：页面标题、卡片内主行标题。
        static let title = Font.system(size: 13, weight: .semibold)
        /// 正文：标签、值、按钮文字。
        static let body = Font.system(size: 12)
        /// 标注：卡片小标题、说明、辅助信息。
        static let caption = Font.system(size: 11)
        /// 等宽数字：路径、URL、密钥、耗时、时间戳。
        static let mono = Font.system(size: 11, design: .monospaced)
    }

    /// 控件尺寸：桌面端按钮 22–32pt，这里统一 26pt；图标按钮 24pt 命中区 + 14pt 图标。
    enum Size {
        static let button: CGFloat = 26
        static let iconButton: CGFloat = 24
        static let icon: CGFloat = 14
        static let row: CGFloat = 54

        /// 图标字号也收进 token：SF Symbols 需要按上下文微调光学重量，
        /// 但取值必须来自这里，不允许再在视图里写裸数字。
        static let iconXXS: CGFloat = 8    // 胶囊内的小对勾/小叉
        static let iconXS: CGFloat = 9     // 胶囊内符号、面包屑箭头
        static let iconS: CGFloat = 10     // 行尾 chevron、内联提示图标
        static let iconM: CGFloat = 12     // 列表中图标、Inspect 提示
        static let iconL: CGFloat = 13     // 侧边栏、卡片内图标
        static let iconXL: CGFloat = 16    // 引导页标题旁的大图标
        static let iconXXL: CGFloat = 26   // 空态图形
    }

    /// 填充层级：全部由前景色透明度推导，浅色/深色自动反向。
    enum Fill {
        static let card = 0.045
        static let cardHover = 0.065
        static let control = 0.06
        static let controlPressed = 0.12
        static let track = 0.035
        static let chip = 0.07
        static let chipStrong = 0.14
        static let hairline = 0.14
    }
}

/// 单色强调层级。这是全项目唯一的「语气」抽象：
/// 任何需要表达重要程度的地方都选一档，而不是挑一个颜色。
///
/// | 层级 | 文字 | 底色 | 典型用途 |
/// | --- | --- | --- | --- |
/// | `.quiet`    | 次级灰 | 无（1px 描边） | 正常、无事的常驻状态 |
/// | `.normal`   | 主文字 | 7% 填充 | 需要注意但不需要动手 |
/// | `.strong`   | 主文字 + semibold | 14% 填充 | 需要人工介入 |
/// | `.inverted` | 反白 | 实心黑/白 | 最高优先级、唯一的主操作 |
enum Emphasis {
    case quiet, normal, strong, inverted

    /// 文字与图标色
    var color: Color {
        switch self {
        case .quiet: return .secondary
        case .normal, .strong: return .primary
        case .inverted: return Color(nsColor: .windowBackgroundColor)
        }
    }

    /// 胶囊/徽标底色
    var fill: Color {
        switch self {
        case .quiet: return .clear
        case .normal: return Color.primary.opacity(Tok.Fill.chip)
        case .strong: return Color.primary.opacity(Tok.Fill.chipStrong)
        case .inverted: return .primary
        }
    }

    /// 胶囊描边（仅 quiet 需要，其余靠填充区分）
    var border: Color {
        self == .quiet ? Color.primary.opacity(Tok.Fill.hairline) : .clear
    }

    var weight: Font.Weight {
        self == .strong || self == .inverted ? .semibold : .regular
    }

    /// 实心主按钮：黑底白字（深色模式自动反转为白底黑字）
    var isProminent: Bool { self == .inverted }
}

/// 健康状态。菜单栏图标与面板的状态胶囊都由它驱动，
/// 保证「同一个状态在任何地方都是同一个形状和同一句话」。
///
/// 没有颜色可用，所以四态靠 **符号形状 + 强调层级** 双重编码：
/// 即使不读文字，也能从轮廓分辨「正常 / 快到期 / 凭据坏 / 没起来」。
enum HealthState {
    /// 服务没起来
    case down
    case unverified
    case verificationFailed
    /// 端口通，但凭据有问题
    case credentialBroken
    /// 凭据剩余不足 3 天
    case expiringSoon
    /// 服务正常、凭据可用
    case healthy

    static func resolve(_ health: Health) -> HealthState {
        if !health.reachable { return .down }
        if health.verification == "unverified" { return .unverified }
        if health.verification == "failed" { return .verificationFailed }
        if !health.ok { return .credentialBroken }
        if let days = health.expiresInDays, days < 3 { return .expiringSoon }
        return .healthy
    }

    var text: String {
        switch self {
        case .down: return "服务未运行"
        case .unverified: return "上游待验证"
        case .verificationFailed: return "上游验证失败"
        case .credentialBroken: return "凭据异常"
        case .expiringSoon: return "凭据即将到期"
        case .healthy: return "运行中"
        }
    }

    /// 四态对应的强调层级：越需要动手，视觉越重。
    var emphasis: Emphasis {
        switch self {
        case .down: return .inverted
        case .unverified: return .normal
        case .verificationFailed, .credentialBroken: return .strong
        case .expiringSoon: return .normal
        case .healthy: return .quiet
        }
    }

    /// 四态对应的形状：对勾 / 时钟 / 三角 / 叉。这是无彩色时的主要区分手段。
    var symbol: String {
        switch self {
        case .down: return "xmark"
        case .unverified: return "clock"
        case .verificationFailed, .credentialBroken: return "exclamationmark.triangle.fill"
        case .expiringSoon: return "clock.fill"
        case .healthy: return "checkmark"
        }
    }

    /// 菜单栏图标。**永远是铃铛**——应用标识不能被状态编码吃掉。
    /// 四态用铃铛的四个变体区分：干净铃铛 / 带提醒点 / 加圈加重 / 打斜杠。
    var menuSymbol: String {
        switch self {
        case .down: return "bell.slash.fill"
        case .unverified: return "bell"
        case .verificationFailed, .credentialBroken: return "bell.badge.circle.fill"
        case .expiringSoon: return "bell.badge.fill"
        case .healthy: return "bell.fill"
        }
    }

    /// 首屏一句话结论（面板共用）
    var headline: String {
        switch self {
        case .down: return "桥接服务没有响应"
        case .unverified: return "上游尚未验证"
        case .verificationFailed: return "上游验证失败"
        case .credentialBroken: return "上游凭据需要处理"
        case .expiringSoon: return "能正常用，但凭据快到期了"
        case .healthy: return "桥接服务在运行"
        }
    }

    /// 下一步做什么。失败必须可解释、可恢复，不能只给一个叉。
    var detail: String {
        switch self {
        case .down:
            return "服务没有运行。到对应智能体的详情页点「启动」；仍不行就看服务日志。"
        case .unverified:
            return "本机服务已响应，尚未确认上游权限。"
        case .verificationFailed:
            return "未能验证上游，请在智能体详情页检查错误后重试。"
        case .credentialBroken:
            return "本机服务已响应，暂时无法确认账号状态。请在智能体详情页检查连接。"
        case .expiringSoon:
            return "凭据会在 3 天内过期。现在不用动，到期前重新登录一次 TeleAgent 即可。"
        case .healthy:
            return "本机服务已响应。模型访问权限以实际调用为准。"
        }
    }

    /// 成功度：用于判断「是否需要用户动手」，避免只看文案字符串比较
    var needsAction: Bool { self == .down || self == .credentialBroken || self == .verificationFailed }
}

// MARK: - 通用组件
//
// 全部组件只允许使用上面的 Tok / Emphasis，任何视图里出现
// `Color.blue`、`.accentColor`、`Color.green` 这类彩色或硬编码字号/圆角，都视为回归。

/// 卡片容器。`dense` 用于菜单栏面板（信息密度高），窗口里用默认档。
struct Card<Content: View>: View {
    let title: String
    var trailing: AnyView?
    var dense = false
    let content: Content

    init(_ title: String,
         dense: Bool = false,
         @ViewBuilder trailing: () -> some View = { EmptyView() },
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.dense = dense
        self.trailing = AnyView(trailing())
        self.content = content()
    }

    private var pad: CGFloat { dense ? Tok.Sp.m - 2 : Tok.Sp.l }
    private var gap: CGFloat { dense ? Tok.Sp.s - 2 : Tok.Sp.m }

    var body: some View {
        VStack(alignment: .leading, spacing: gap) {
            HStack(spacing: Tok.Sp.s) {
                Text(title)
                    .font(Tok.F.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: Tok.Sp.s)
                trailing
            }
            content
        }
        .padding(pad)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Tok.R.card, style: .continuous)
                .fill(Color.primary.opacity(Tok.Fill.card))
        )
    }
}

/// 键值行。所有页面共用同一套：
/// - `labelWidth` 固定标签列，保证同一张卡片里标签纵向对齐；
/// - `valueAlignment` 让数值列右对齐，纵向可比；
/// - 默认「标签左、值占满剩余宽度」，长 URL/路径不会被挤成省略号。
struct KeyValueRow: View {
    let label: String
    let value: String
    var mono = false
    /// 值的强调层级；nil = 主文字常规字重
    var emphasis: Emphasis?
    var labelWidth: CGFloat?
    var valueAlignment: HorizontalAlignment = .leading

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tok.Sp.s) {
            Text(label)
                .font(Tok.F.body)
                .foregroundStyle(.secondary)
                .frame(width: labelWidth, alignment: .leading)
                .layoutPriority(1)
            Text(value)
                .font(mono ? Tok.F.mono : Tok.F.body)
                .fontWeight(emphasis?.weight ?? .regular)
                .foregroundStyle(emphasis?.color ?? .primary)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: valueAlignment == .trailing ? .trailing : .leading)
        }
    }
}

/// 状态胶囊。四档强调决定了它的轻重：常驻状态轻、需要动手的状态重。
struct Pill: View {
    let text: String
    let emphasis: Emphasis
    var symbol: String?

    var body: some View {
        HStack(spacing: 5) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: Tok.Size.iconXS, weight: .bold))
            } else {
                Circle()
                    .fill(emphasis.color)
                    .frame(width: 5, height: 5)
            }
            Text(text)
                .font(Tok.F.caption)
                .fontWeight(emphasis.weight)
                .lineLimit(1)
        }
        .foregroundStyle(emphasis.color)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(
            Capsule()
                .fill(emphasis.fill)
                .overlay(Capsule().strokeBorder(emphasis.border, lineWidth: 1))
        )
    }
}

/// 带 hover 反馈的圆角填充背景。
///
/// 为什么不用 `.onHover` + `@State`：本机这套 swiftc（Command Line Tools）没有随
/// SwiftUI 发布 `SwiftUIMacros` 插件，`@State` 宏无法展开；而项目坚持「零第三方
/// 依赖 + swiftc 直接编译」，所以 hover 用 AppKit 的 NSTrackingArea 自己实现。
/// 好处是顺带拿到了真正稳定的 hover 反馈（SwiftUI 版在 ButtonStyle 里也用不了）。
///
/// 用 draw(_:) 而不是 layer 背景，是为了让离屏快照（cacheDisplay）也能拍到填充；
/// layer 背景在 NSHostingView 的离屏渲染里会丢。
struct HoverBackground: NSViewRepresentable {
    var resting: Double = 0
    var hovering: Double = Tok.Fill.control
    var pressedFill: Double = Tok.Fill.controlPressed
    var pressed = false
    var radius: CGFloat = Tok.R.control
    var borderOpacity: Double = 0

    func makeNSView(context: Context) -> HoverView {
        let view = HoverView()
        apply(to: view)
        return view
    }

    func updateNSView(_ nsView: HoverView, context: Context) {
        apply(to: nsView)
    }

    private func apply(to view: HoverView) {
        view.resting = resting
        view.hoveringFill = hovering
        view.pressedFill = pressedFill
        view.isPressed = pressed
        view.borderOpacity = borderOpacity
        view.cornerRadius = radius
        view.needsDisplay = true
    }

    final class HoverView: NSView {
        var resting = 0.0
        var hoveringFill = Tok.Fill.control
        var pressedFill = Tok.Fill.controlPressed
        var isPressed = false
        var borderOpacity = 0.0
        var cornerRadius: CGFloat = Tok.R.control
        private var inside = false

        override var isFlipped: Bool { true }

        /// 背景只负责画，不参与命中测试，点击要落到它上面的按钮上。
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self, userInfo: nil))
        }

        override func mouseEntered(with event: NSEvent) {
            inside = true
            needsDisplay = true
        }

        override func mouseExited(with event: NSEvent) {
            inside = false
            needsDisplay = true
        }

        private var fillAlpha: Double {
            if isPressed { return pressedFill }
            return inside ? max(resting, hoveringFill) : resting
        }

        override func draw(_ dirtyRect: NSRect) {
            let alpha = fillAlpha
            guard alpha > 0 || borderOpacity > 0 else { return }
            let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
            let path = NSBezierPath(roundedRect: rect,
                                    xRadius: cornerRadius, yRadius: cornerRadius)
            if alpha > 0 {
                NSColor.labelColor.withAlphaComponent(alpha).setFill()
                path.fill()
            }
            if borderOpacity > 0 {
                NSColor.labelColor.withAlphaComponent(borderOpacity).setStroke()
                path.lineWidth = 1
                path.stroke()
            }
        }
    }
}

/// 次要按钮：6% 填充、无描边；hover 略深、按下 12%。
struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Tok.F.body)
            .foregroundStyle(.primary)
            .padding(.horizontal, Tok.Sp.m)
            .frame(height: Tok.Size.button)
            .background(HoverBackground(pressed: configuration.isPressed))
            .contentShape(Rectangle())
    }
}

/// 图标按钮：24×24 命中区 + 14pt 图标（对齐 ui-flow §9），必须有 label。
struct IconButton: View {
    let systemName: String
    let label: String
    var emphasis: Emphasis?
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: Tok.Size.icon, weight: .regular))
                .foregroundStyle(emphasis?.color ?? Color.secondary)
                .frame(width: Tok.Size.iconButton, height: Tok.Size.iconButton)
                .background(HoverBackground(resting: 0, hovering: 0.07,
                                            radius: Tok.R.control - 2))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// 复制图标按钮：`doc.on.doc → checkmark` 停留 1.2 秒，不弹 toast。
struct CopyIconButton: View {
    @ObservedObject var model: BridgeModel
    let tag: String
    let label: String
    var action: () -> Void

    var body: some View {
        let copied = model.copiedTag == tag
        return IconButton(systemName: copied ? "checkmark" : "doc.on.doc",
                          label: copied ? "已复制" : label,
                          emphasis: copied ? .strong : nil,
                          action: action)
    }
}

// MARK: - 面板
//
// 面板的职责是「瞄一眼就走」：首屏必须同时回答三个问题——服务活着吗、
// 凭据还能用多久、接入信息在哪复制。因此顺序固定为 服务 → 凭据 → 模型 →
// API Key → 最近请求，底部四个文字按钮常驻，不随内容滚动。

struct PanelView: View {
    @ObservedObject var model: BridgeModel

    private var state: HealthState { HealthState.resolve(model.panelHealth) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.35)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: Tok.Sp.s) {
                    serviceCard
                    credentialCard
                    recentCard
                }
                .padding(.horizontal, Tok.Sp.m)
                .padding(.vertical, Tok.Sp.s)
            }
            Divider().opacity(0.35)
            footer
        }
        .frame(width: 320, height: 450)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // ---------------------------------------------------------- 头部

    private var header: some View {
        HStack(spacing: Tok.Sp.s) {
            Text("Pier")
                .font(Tok.F.title)
            if let notice = model.notice {
                Text(notice)
                    .font(Tok.F.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .transition(.opacity)
            }
            Spacer(minLength: Tok.Sp.s)
            Pill(text: state.text, emphasis: state.emphasis, symbol: state.symbol)
                .accessibilityLabel("服务状态：\(state.text)")
        }
        .animation(.easeOut(duration: 0.2), value: model.notice)
        .padding(.horizontal, Tok.Sp.l)
        .padding(.vertical, Tok.Sp.m)
    }

    // ---------------------------------------------------------- 服务

    private var serviceCard: some View {
        Card("服务", dense: true) {
            VStack(spacing: 6) {
                HStack(spacing: Tok.Sp.s) {
                    Text(model.panelSpec?.name ?? "Base URL")
                        .font(Tok.F.body)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: Tok.Sp.s)
                    Text(model.panelBaseURL + "/v1")
                        .font(Tok.F.mono)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    CopyIconButton(model: model, tag: "panel-url", label: "复制 Base URL") {
                        model.copyBaseURLTagged("panel-url", agentID: model.panelAgentID)
                    }
                }
                KeyValueRow(label: "端口", value: portText, mono: true)
                KeyValueRow(label: "模型", value: panelModelText, mono: true)
                KeyValueRow(label: "限流", value: rateText)
                KeyValueRow(label: "队列", value: queueText, emphasis: queueEmphasis)
                KeyValueRow(label: "运行时", value: uptimeText)
            }
        }
    }

    // ---------------------------------------------------------- 凭据

    private var credentialCard: some View {
        Card("凭据", dense: true) {
            VStack(spacing: 6) {
                KeyValueRow(label: "来源",
                            value: model.panelHealth.reachable ? model.panelHealth.source : "—",
                            mono: true)
                KeyValueRow(label: "到期", value: expiryText, mono: true, emphasis: expiryEmphasis)
                if state == .expiringSoon || state == .credentialBroken || state == .verificationFailed || state == .unverified {
                    Text(model.panelHealth.credentialError ?? state.detail)
                        .font(Tok.F.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    // ---------------------------------------------------------- 最近请求

    private var recentCard: some View {
        Card("最近请求", dense: true) {
            Group {
                switch model.panelStatsPhase {
                case .loading:
                    loadingRows
                case .failed where model.panelStats == nil:
                    failedHint
                default:
                    if let stats = model.panelStats, !stats.recent.isEmpty {
                        recentRows(stats)
                    } else {
                        emptyHint
                    }
                }
            }
        }
    }

    private func recentRows(_ stats: BridgeStats) -> some View {
        VStack(spacing: Tok.Sp.xs) {
            ForEach(Array(stats.recent.prefix(4).enumerated()), id: \.offset) { _, entry in
                HStack(spacing: Tok.Sp.s) {
                    // 无彩色：失败用实心叉 + 主文字色，成功用次级勾，靠形状与深浅区分
                    Image(systemName: entry.failed ? "xmark" : "checkmark")
                        .font(.system(size: Tok.Size.iconXXS, weight: .bold))
                        .foregroundStyle(entry.failed ? Color.primary : Color.secondary)
                        .frame(width: 10)
                    Text(Fmt.clock(entry.date))
                        .font(Tok.F.mono)
                        .foregroundStyle(.secondary)
                    Text(entry.model)
                        .font(Tok.F.mono)
                        .lineLimit(1)
                    Spacer(minLength: Tok.Sp.xs)
                    // 用 String 而不是直接插值 Int：SwiftUI 的 Text 会把整数按
                    // 本地化分组格式化成「1,840」，在等宽列里很别扭。
                    Text(Fmt.duration(entry.ms))
                        .font(Tok.F.mono)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 46, alignment: .trailing)
                }
            }
            if stats.requests.errors > 0 {
                HStack(spacing: Tok.Sp.s) {
                    Text("失败 \(stats.requests.errors) / 共 \(stats.requests.total)")
                        .font(Tok.F.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                    Spacer(minLength: 0)
                }
                .padding(.top, Tok.Sp.xs)
            }
        }
    }

    private var loadingRows: some View {
        HStack(spacing: Tok.Sp.s) {
            ProgressView().controlSize(.mini)
            Text("正在读取运行统计…")
                .font(Tok.F.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .frame(height: 32)
    }

    private var emptyHint: some View {
        HStack(spacing: Tok.Sp.s) {
            Text("还没有请求记录")
                .font(Tok.F.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .frame(minHeight: 24)
    }

    /// 面板里的失败提示要压在一行以内：这张卡片高度有限，两行正文会把
    /// 底部按钮挤出可视区。详细原因留给窗口的请求页。
    private var failedHint: some View {
        HStack(spacing: Tok.Sp.s) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: Tok.Size.iconM))
                .foregroundStyle(.primary)
            Text("读不到统计，服务可能刚重启")
                .font(Tok.F.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: Tok.Sp.xs)
            Button("重试") { model.retryStats() }
                .buttonStyle(SecondaryButtonStyle())
        }
        .frame(minHeight: 26)
    }

    // ---------------------------------------------------------- 底部

    private var footer: some View {
        HStack(spacing: Tok.Sp.l) {
            footButton("日志") { model.openLogs(for: model.panelAgentID) }
            footButton(model.panelHealth.reachable ? "停止" :
                (model.panelAgentID == "chatgpt" && CodexClient.path == nil ? "安装并启动" : "启动")) {
                if model.panelHealth.reachable {
                    model.stopService(for: model.panelAgentID)
                } else {
                    model.startService(for: model.panelAgentID)
                }
            }
            if model.panelHealth.reachable { footButton("重启") { model.restartService(for: model.panelAgentID) } }
            Spacer(minLength: Tok.Sp.s)
            footButton("退出") { model.quit() }
        }
        .padding(.horizontal, Tok.Sp.l)
        .padding(.vertical, Tok.Sp.s)
    }

    private func footButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(Tok.F.caption)
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    // ---------------------------------------------------------- 派生文本

    private var portText: String {
        String(model.panelSpec?.port ?? 8642)
    }

    private var defaultModel: String {
        model.panelStats.flatMap { $0.default_model.isEmpty ? nil : $0.default_model } ?? "—"
    }

    /// 面板服务卡里的「模型」字段：只显示当前这一个模型。
    private var panelModelText: String {
        guard model.panelHealth.reachable else { return "—" }
        guard let id = model.panelStats?.default_model, !id.isEmpty else { return "—" }
        if let m = model.panelStats?.models?.first(where: { $0.id == id }),
           let name = m.display_name, !name.isEmpty {
            return "\(name) · \(id)"
        }
        return id
    }

    private var rateText: String {
        guard let stats = model.panelStats else { return "串行 · ≥1500ms" }
        return "串行 · ≥\(stats.rate.min_interval_ms)ms"
    }

    private var queueText: String {
        guard let stats = model.panelStats else { return "—" }
        return stats.requests.pending == 0 ? "空闲" : "\(stats.requests.pending) 个等待"
    }

    private var queueEmphasis: Emphasis? {
        guard let stats = model.panelStats, stats.requests.pending > 0 else { return nil }
        return .strong
    }

    private var uptimeText: String {
        guard let stats = model.panelStats else { return "—" }
        return Fmt.uptime(stats.uptime_ms)
    }

    private var expiryText: String {
        guard model.panelHealth.expiresAtMs > 0 else { return "—" }
        return Fmt.expiry(model.panelHealth.expiresAtMs)
    }

    /// 到期紧迫度：过期=最高一档，3 天内=需要看一眼，其余保持常规。
    private var expiryEmphasis: Emphasis? {
        guard let days = model.panelHealth.expiresInDays else { return nil }
        // 注意：KeyValueRow 只取 emphasis 的前景色，`.inverted` 是反白色，
        // 在浅色背景上会看不见，所以这里用最高一档的 `.strong`。
        if days < 0 { return .strong }
        if days < 3 { return .strong }
        return nil
    }
}

// MARK: - 窗口应用
//
// 面板是「瞄一眼」，窗口是「看清楚、做操作」。沿用 macOS 常规窗口结构：
// 左侧 200pt 固定侧边栏（选中态用强调色 14% 填充），右侧内容区 24pt 留白，
// 卡片与面板共用同一套 Tok / Card / KeyValueRow。
//
// 窗口里的字只有四个档位：页面标题 20（每屏一次）、行标题 13、正文 12、标注 11，
// 外加等宽的 11 用于路径/URL/密钥/耗时。按钮一律用系统 .bordered / .borderedProminent，
// 以便自动获得 focus ring、深浅模式与系统强调色适配。

enum Page: String, CaseIterable, Identifiable {
    case agents, credential, models, requests, settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .agents: return "智能体"
        case .credential: return "凭据"
        case .models: return "模型"
        case .requests: return "请求"
        case .settings: return "设置"
        }
    }

    var symbol: String {
        switch self {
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
        static let s: CGFloat = 8
        static let m: CGFloat = 16
        static let l: CGFloat = 24
        static let xl: CGFloat = 32
    }

    enum Size {
        static let sidebar: CGFloat = 200
        static let row: CGFloat = 52
        static let iconTile: CGFloat = 28
        /// 详情页内容宽度达到两张 440pt 卡片及间距时切换双列。
        static let doubleColumn: CGFloat = 896
    }

    /// 唯一的显示档：页面主标题、引导主标题。每屏只出现一次。
    static let display = Font.system(size: 20, weight: .semibold)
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

    /// 耗时：超过 1s 用秒，保留一位小数；否则毫秒整数
    static func duration(_ ms: Double) -> String {
        ms >= 1000 ? String(format: "%.1fs", ms / 1000) : "\(Int(ms))ms"
    }
}

// MARK: 通用按钮

/// 次要动作：系统 .bordered，自动带 focus ring 与深浅模式。
struct ActionButton: View {
    let title: String
    var symbol: String?
    var disabled = false
    let action: () -> Void

    init(_ title: String, symbol: String? = nil, disabled: Bool = false,
         action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.disabled = disabled
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            if let symbol {
                Label(title, systemImage: symbol)
            } else {
                Text(title)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .font(Tok.F.body)
        .disabled(disabled)
    }
}

/// 黑白主按钮：实心前景色底 + 反白文字（深色模式自动反转为白底黑字）。
///
/// 不用 `.borderedProminent`，因为它一定会上系统强调色（默认蓝），
/// 与我们「全项目无彩色」的约束冲突。
struct MonochromeProminentStyle: ButtonStyle {
    var large = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Tok.F.body)
            .fontWeight(.semibold)
            .foregroundStyle(Color(nsColor: .windowBackgroundColor))
            .padding(.horizontal, Tok.Sp.m + 2)
            .frame(height: large ? 30 : Tok.Size.button)
            .background(
                RoundedRectangle(cornerRadius: Tok.R.control, style: .continuous)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.75 : 1))
            )
            .contentShape(Rectangle())
            // 反白按钮永远是最重的一档，按下时略微变淡即可，不加阴影
    }
}

/// 主操作按钮。全屏同一时刻只应该有一个。
struct PrimaryActionButton: View {
    let title: String
    var symbol: String?
    var large = false
    var disabled = false
    let action: () -> Void

    init(_ title: String, symbol: String? = nil, large: Bool = false,
         disabled: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.large = large
        self.disabled = disabled
        self.action = action
    }

    var body: some View {
        Group {
            if let symbol {
                Button(action: action) { Label(title, systemImage: symbol) }
            } else {
                Button(action: action) { Text(title) }
            }
        }
        .buttonStyle(MonochromeProminentStyle(large: large))
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
    }
}

/// 单色开关。
///
/// 不用系统 `Toggle(.switch)`：它的「开」态轨道固定用系统强调色（默认蓝），
/// 在灰度界面里是唯一的彩色元素，而且非 key window 下会退化成灰，不可控。
/// 这里用前景色自绘：开=实心轨道+反白圆点，关=浅灰轨道+灰色圆点。
struct MonoToggle: View {
    let isOn: Bool
    var label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Capsule()
                .fill(isOn ? Color.primary : Color.primary.opacity(0.16))
                .frame(width: 34, height: 20)
                .overlay(alignment: isOn ? .trailing : .leading) {
                    Circle()
                        .fill(isOn ? Color(nsColor: .windowBackgroundColor) : Color.primary.opacity(0.5))
                        .frame(width: 16, height: 16)
                        .padding(2)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.12), value: isOn)
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? "已开启" : "已关闭")
    }
}

/// 纯文字动作。黑白主题下没有颜色可以表达「这是链接」，
/// 所以用主文字色 + 下划线；hover 时下划线加深。
struct TextLink: View {
    let title: String
    var symbol: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: Tok.Size.iconS, weight: .medium))
                }
                Text(title)
                    .font(Tok.F.body)
                    .underline()
            }
            .foregroundStyle(.primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 智能体列表行：可点时有 hover 与按下反馈，不可点时保持静态。
struct AgentRowButtonStyle: ButtonStyle {
    var clickable: Bool

    func makeBody(configuration: Configuration) -> some View {
        HoverFill(pressed: configuration.isPressed,
                  resting: clickable ? 0 : 0,
                  hovering: clickable ? Tok.Fill.control : 0,
                  pressedFill: clickable ? Tok.Fill.controlPressed : 0,
                  radius: Tok.R.control) {
            configuration.label
        }
    }
}

/// 带 hover 反馈的圆角填充（行、按钮共用）。按下时立即变深，不依赖动画。
struct HoverFill<Content: View>: View {
    let pressed: Bool
    let resting: Double
    let hovering: Double
    let pressedFill: Double
    let radius: CGFloat
    let content: Content

    init(pressed: Bool, resting: Double, hovering: Double, pressedFill: Double,
         radius: CGFloat, @ViewBuilder content: () -> Content) {
        self.pressed = pressed
        self.resting = resting
        self.hovering = hovering
        self.pressedFill = pressedFill
        self.radius = radius
        self.content = content()
    }

    var body: some View {
        content
            .background(HoverBackground(resting: resting,
                                        hovering: hovering,
                                        pressedFill: pressedFill,
                                        pressed: pressed,
                                        radius: radius))
    }
}

// MARK: 空态 / 加载态 / 失败态

/// 统一空态：图标 + 一句结论 + 一句下一步 + 可选动作。
/// 空态永远给出「下一步能做什么」，不留纯空白。
struct EmptyStateBlock: View {
    var symbol: String = "tray"
    let title: String
    let message: String
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: Tok.Sp.s) {
            Image(systemName: symbol)
                .font(.system(size: Tok.Size.iconXXL, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(Tok.F.body)
            Text(message)
                .font(Tok.F.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let actionTitle, let action {
                ActionButton(actionTitle, action: action)
                    .padding(.top, Tok.Sp.xs)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Tok.Sp.xl)
    }
}

/// 加载占位：克制地用系统指示器 + 一行字，不做骨架屏动画。
struct LoadingRow: View {
    var text = "正在读取…"
    var body: some View {
        HStack(spacing: Tok.Sp.s) {
            ProgressView().controlSize(.small)
            Text(text)
                .font(Tok.F.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .frame(height: 40)
    }
}

/// 失败条：一句为什么 + 一个重试入口。
/// 单色下靠「三角符号 + 左侧 2pt 竖线 + 浅灰底」表达「这里有问题」，
/// 不用整屏红，也不靠颜色。
struct InlineFailure: View {
    let message: String
    var retry: (() -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tok.Sp.s) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: Tok.Size.iconS + 1))
                .foregroundStyle(.primary)
            Text(message)
                .font(Tok.F.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Tok.Sp.s)
            if let retry {
                ActionButton("重试", action: retry)
            }
        }
        .padding(Tok.Sp.m)
        .background(
            RoundedRectangle(cornerRadius: Tok.R.control, style: .continuous)
                .fill(Color.primary.opacity(Tok.Fill.track))
        )
        .overlay(alignment: .leading) {
            // 左侧一条 2pt 实线：不读文字也能看出这是一条提示而非普通区块。
            // 用 Capsule 而不是带圆角的矩形，圆角无需再引入一个魔法数字。
            Capsule()
                .fill(Color.primary.opacity(0.55))
                .frame(width: 2)
                .padding(.vertical, Tok.Sp.xs)
        }
    }
}

// MARK: 主视图

struct MainView: View {
    @ObservedObject var model: BridgeModel

    var body: some View {
        Group {
            if model.onboarding {
                OnboardView(model: model)
                    .transition(.opacity)
            } else {
                HStack(spacing: 0) {
                    sidebar
                    Divider()
                    detail
                }
                .transition(.opacity)
            }
        }
        .frame(minWidth: model.onboarding ? nil : 720, minHeight: model.onboarding ? nil : 520)
        .background(Color(nsColor: .windowBackgroundColor))
        // ui-flow §9：页面间 200ms crossfade，不滑动整窗
        .animation(.easeInOut(duration: 0.2), value: model.onboarding)
    }

    // ---------------------------------------------------------- 侧边栏

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Tok.Sp.s) {
                PierMark()
                    .frame(width: 20, height: 20)
                Text("Pier")
                    .font(Tok.F.title)
            }
            .padding(.horizontal, WinTok.Sp.m)
            .padding(.top, WinTok.Sp.l - 4)
            .padding(.bottom, WinTok.Sp.m)

            VStack(spacing: 1) {
                ForEach(Page.allCases) { page in
                    sideItem(page)
                }
            }
            .padding(.horizontal, Tok.Sp.s)

            Spacer(minLength: WinTok.Sp.m)

            VStack(alignment: .leading, spacing: Tok.Sp.xs) {
                Button {
                    model.page = .agents
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: state.symbol)
                            .font(.system(size: Tok.Size.iconXS, weight: .bold))
                            .foregroundStyle(state.needsAction ? .primary : .secondary)
                        Text(state.text)
                            .font(Tok.F.caption)
                            .foregroundStyle(state.needsAction ? .primary : .secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("查看服务状态")

                Text(versionText)
                    .font(Tok.F.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, WinTok.Sp.m)
            .padding(.bottom, WinTok.Sp.m)
        }
        .frame(width: WinTok.Size.sidebar)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    private func sideItem(_ page: Page) -> some View {
        let selected = model.page == page
        return Button {
            // 点侧边栏永远回到该页的根视图：从「智能体」详情页切走再点回来时，
            // 应该看到列表，而不是又落回上一次打开的详情。
            if page == .agents { model.closeAgentDetail() }
            model.page = page
        } label: {
            HStack(spacing: Tok.Sp.s + 2) {
                Image(systemName: page.symbol)
                    .font(.system(size: Tok.Size.iconL, weight: .medium))
                    .frame(width: 18, alignment: .leading)
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                Text(page.title)
                    .font(Tok.F.body)
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Tok.Sp.s)
            .frame(height: 28)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: Tok.R.control, style: .continuous)
                    .fill(selected ? Color.primary.opacity(Tok.Fill.chipStrong) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(page.title)
    }

    // ---------------------------------------------------------- 内容区

    private var detail: some View {
        GeometryReader { proxy in
            detailContent(wide: proxy.size.width >= WinTok.Size.doubleColumn + 2 * WinTok.Sp.l)
        }
    }

    private func detailContent(wide: Bool) -> some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: WinTok.Sp.m) {
                pageHeader
                switch model.page {
                case .agents: agentsPage(wide: wide)
                case .credential: credentialPage
                case .models: modelsPage
                case .requests: requestsPage
                case .settings: settingsPage
                }
            }
            .padding(.horizontal, WinTok.Sp.l)
            .padding(.top, WinTok.Sp.m)
            .padding(.bottom, WinTok.Sp.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(alignment: .bottom) {
            if let notice = model.notice {
                Text(notice).font(Tok.F.body).padding(Tok.Sp.s)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Tok.R.control))
                    .padding(Tok.Sp.m).allowsHitTesting(false)
            }
        }
    }

    /// 页面头。智能体详情页有自己的面包屑 + 大标题（在卡片里），
    /// 这里就不再重复一个同名标题，避免同屏出现两个 20pt 标题。
    @ViewBuilder
    private var pageHeader: some View {
        if model.page == .agents, let agent = model.agentDetail {
            agentBreadcrumb(agent.name)
                .padding(.bottom, Tok.Sp.xs)
        } else {
            // 标题只留一行，不再在下面附带解释副标题（各模块的说明靠界面本身表达）。
            Text(model.page.title)
                .font(WinTok.display)
                .padding(.bottom, Tok.Sp.s)
        }
    }

    // ---------------------------------------------------------- 智能体
    //
    // 交互模型（v1.5 重构）：
    //   · 这一页只负责回答「本机有什么」。列表是主视图，不再把接入信息堆在顶部。
    //   · 点一个「已暴露」的行 → 推入该智能体的配置页，Base URL / API Key /
    //     模型 / 运维动作都在那里，信息跟着对象走，而不是浮在页面顶部。
    //   · 点「仅检测到」的行 → 不跳页，给一句解释（没有可配置的东西，跳过去只会是空页）。
    //   · 详情页左上角有返回，⌘[ 等价；面包屑让层级可读。

    @ViewBuilder
    private func agentsPage(wide: Bool) -> some View {
        if let agent = model.agentDetail {
            agentDetailPage(agent, wide: wide)
                .transition(.opacity)
        } else {
            agentsListPage
                .transition(.opacity)
        }
    }

    private var agentsListPage: some View {
        Group {
            if model.agentScanning || (model.agentScanError != nil && !model.agentScanned) {
                agentScanningPage
            } else {
                agentsResultsPage
            }
        }
        .onAppear {
            if !model.agentScanned, !model.agentScanning { model.scanAgents() }
        }
    }

    // ---------------------------------------------------- 扫描状态页
    // 点「重新扫描」后先进入这一页：整屏只表达「正在扫描」一件事，
    // 进度条 + 当前检查项 + 实时命中的条目逐条追加；结束后切到结果页。

    private var agentScanningPage: some View {
        VStack(alignment: .leading, spacing: WinTok.Sp.m) {
            HStack(spacing: Tok.Sp.s) {
                if model.agentScanError != nil {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: Tok.Size.iconXL))
                    Text("扫描没有完成")
                        .font(WinTok.display)
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(1.2)
                        .frame(width: 22, height: 22)
                    Text("正在扫描本机智能体…")
                        .font(WinTok.display)
                }
                Spacer(minLength: 0)
            }

            Text(model.agentScanError ?? model.agentScanCaption)
                .font(Tok.F.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .animation(.easeInOut(duration: 0.2), value: model.agentScanCaption)

            // 不确定总量时 HIG 建议用不确定进度；这里已知项数，用确定性进度条更诚实
            ProgressView(value: model.agentScanProgress)
                .progressViewStyle(.linear)
                .padding(.top, Tok.Sp.xs)

            if !model.findings.isEmpty || !model.agentFindings.isEmpty {
                let live = model.agentFindings
                Card("扫描中已发现") {
                    VStack(spacing: 0) {
                        ForEach(Array(live.enumerated()), id: \.element.id) { index, agent in
                            if index > 0 { Divider().opacity(0.25) }
                            HStack(spacing: Tok.Sp.s) {
                                IconTile(symbol: agent.symbol)
                                Text(agent.name)
                                    .font(Tok.F.body)
                                Spacer(minLength: Tok.Sp.s)
                                Pill(text: agent.bridgeStatusText, emphasis: agent.bridged ? .quiet : .normal)
                            }
                            .frame(height: 38)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                    .animation(.spring(response: 0.35, dampingFraction: 0.8), value: live.count)
                }
            }

            Text("只读取本机安装路径与配置目录，不联网、不读取任何凭据内容。")
                .font(Tok.F.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)

            HStack(spacing: Tok.Sp.s) {
                if model.agentScanError != nil {
                    ActionButton("重新扫描", symbol: "arrow.clockwise") { model.scanAgents() }
                } else {
                    ActionButton("取消扫描") { model.cancelAgentScan() }
                }
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // ---------------------------------------------------- 结果页

    private var agentsResultsPage: some View {
        VStack(alignment: .leading, spacing: WinTok.Sp.m) {
            // 顶部一行只放「全局结论 + 重新扫描」，不重复列表里的任何信息
            summaryStrip
            discoverCard
        }
    }

    /// 全局结论：本机发现了几个、已桥接几个、适配中几个。一行说完，不抢列表的位置。
    private var summaryStrip: some View {
        HStack(spacing: Tok.Sp.s) {
            Image(systemName: state.symbol)
                .font(.system(size: Tok.Size.iconS, weight: .semibold))
                .foregroundStyle(anyServiceRunning ? .secondary : .primary)
            Text(model.agentSummaryText)
                .font(Tok.F.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: Tok.Sp.s)
            ActionButton("重新扫描", symbol: "arrow.clockwise") { model.scanAgents() }
        }
    }

    /// 列表。按「已桥接 / 适配中 / 仅识别」分组，让这个 app 的桥接定位一眼可读。
    private var discoverCard: some View {
        Card("智能体与云端服务") {
            VStack(alignment: .leading, spacing: 0) {
                if let error = model.agentScanError {
                    InlineFailure(message: "扫描中断：\(error)") { model.scanAgents() }
                        .padding(.vertical, Tok.Sp.xs)
                } else if model.agentScanned, model.agentFindings.isEmpty {
                    EmptyStateBlock(
                        symbol: "questionmark.folder",
                        title: "没有检测到已安装的智能体",
                        message: "Pier 只检查安装路径，不读取任何账号信息。装好 TeleAgent、WorkBuddy 或 DeepSeek Harness 后重新扫描。",
                        actionTitle: "重新扫描",
                        action: { model.scanAgents() })
                } else if !model.agentScanned {
                    LoadingRow(text: "准备扫描…")
                } else {
                    // 已桥接：可以进入配置页
                    agentSectionHeader("可配置", detail: "选择服务，配置本机 API")
                    ForEach(model.bridgedAgents) { agent in
                        agentRow(agent)
                            .transition(.opacity)
                    }
                    if !model.pendingAgents.isEmpty {
                        Divider().opacity(0.25).padding(.top, Tok.Sp.xs)
                        agentSectionHeader("桥接适配中", detail: "本机已检测到，适配完成后即可暴露 API")
                        ForEach(model.pendingAgents) { agent in
                            agentRow(agent)
                                .transition(.opacity)
                        }
                    }
                    let others = model.agentFindings.filter { !$0.bridged && !$0.blurb.contains("适配中") }
                    if !others.isEmpty {
                        Divider().opacity(0.25).padding(.top, Tok.Sp.xs)
                        agentSectionHeader("仅识别", detail: "暂不在桥接接入计划内")
                        ForEach(others) { agent in
                            agentRow(agent)
                                .transition(.opacity)
                        }
                    }
                }

                Divider().opacity(0.25)
                HStack(spacing: Tok.Sp.s) {
                    Text("只读探测，不读取任何凭据")
                        .font(Tok.F.caption)
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: 0)
                    suggestionsFootNote
                }
                .padding(.top, Tok.Sp.m)
            }
        }
    }

    private func agentSectionHeader(_ title: String, detail: String) -> some View {
        HStack(spacing: Tok.Sp.s) {
            Text(title)
                .font(Tok.F.caption)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)
            Text(detail)
                .font(Tok.F.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Tok.Sp.s)
        .padding(.top, Tok.Sp.s)
        .padding(.bottom, Tok.Sp.xs)
    }

    /// 能力预告：灰胶囊，明确是「能识别但不支持接入」。
    private var suggestionsFootNote: some View {
        HStack(spacing: Tok.Sp.xs) {
            ForEach(Array(AgentCatalog.suggestions.prefix(5)), id: \.id) { probe in
                Text(probe.name)
                    .font(Tok.F.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.primary.opacity(Tok.Fill.track)))
            }
        }
    }

    /// 列表行。已桥接的整行可点、带 chevron、hover 加深；
    /// 适配中 / 仅识别的不可点，但用副标题说清桥接进度。
    private func agentRow(_ agent: AgentFinding) -> some View {
        let clickable = agent.bridged
        let running = model.health(for: agent.id).reachable
        let trailing: String = agent.bridged ? "配置" : agent.bridgeStatusText
        return Button {
            model.openAgent(agent)
        } label: {
            HStack(alignment: .center, spacing: Tok.Sp.m) {
                IconTile(symbol: agent.symbol, highlighted: clickable && running)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: Tok.Sp.s) {
                        Text(agent.name)
                            .font(Tok.F.title)
                        Pill(text: agent.pillText, emphasis: agent.pillEmphasis,
                             symbol: agent.pillSymbol)
                        if agent.bridged {
                            // 明确是「它自己的本地 API 服务」，而不是桌面端 App 或整个 Pier
                            let spec = BridgeServices.spec(for: agent.id)
                            Pill(text: running ? "API 运行中" : "API 已停止",
                                 emphasis: running ? .quiet : .strong)
                                .help(running
                                      ? "\(spec?.baseURL ?? "")/v1 正在提供服务（这个智能体自己的桥接进程）"
                                      : "这个智能体的桥接服务已停止；其他智能体不受影响")
                        }
                    }
                    Text(agent.blurb)
                        .font(Tok.F.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text(agent.detail)
                        .font(Tok.F.mono)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: Tok.Sp.s)
                Text(trailing)
                    .font(Tok.F.caption)
                    .foregroundStyle(clickable ? .secondary : .tertiary)
                if clickable {
                    Image(systemName: "chevron.right")
                        .font(.system(size: Tok.Size.iconS, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, Tok.Sp.s)
            .padding(.vertical, Tok.Sp.s)
            .frame(minHeight: Tok.Size.row + 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(AgentRowButtonStyle(clickable: clickable))
        .disabled(!clickable)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(agent.bridged
            ? "\(agent.name)，\(agent.pillText)，按回车打开配置"
            : "\(agent.name)，\(agent.bridgeStatusText)，\(agent.blurb)")
    }

    // ---------------------------------------------------------- 智能体配置页（详情）

    private func agentDetailPage(_ agent: AgentFinding, wide: Bool) -> some View {
        let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: WinTok.Sp.m))
                          : AnyLayout(VStackLayout(alignment: .leading, spacing: WinTok.Sp.m))
        return VStack(alignment: .leading, spacing: WinTok.Sp.m) {
            layout {
                if agent.id == "chatgpt" { chatGPTConnectionCard } else { identityCard(agent) }
                agentMaintenanceCard(agent)
            }
            endpointCard(agent)
        }
    }

    /// 面包屑：智能体 / TeleAgent。第一级可点，回到列表。
    private func agentBreadcrumb(_ name: String) -> some View {
        HStack(spacing: Tok.Sp.xs) {
            Button {
                model.closeAgentDetail()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: Tok.Size.iconXXS, weight: .semibold))
                    Text("智能体")
                        .font(Tok.F.caption)
                }
                .foregroundStyle(.primary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut("[", modifiers: .command)
            .accessibilityLabel("返回智能体列表")

            Image(systemName: "chevron.right")
                .font(.system(size: Tok.Size.iconXXS))
                .foregroundStyle(.tertiary)
            Text(name)
                .font(Tok.F.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var chatGPTConnectionCard: some View {
        let h = model.health(for: "chatgpt")
        let stats = model.stats(for: "chatgpt")
        let phase = model.statsPhase(for: "chatgpt")
        let missing = h.reachable ? h.verification == "missing_cli" : CodexClient.path == nil
        let needsLogin = h.verification == "login_required" || h.verification == "wrong_login"
        let busy = model.transitioning.contains("chatgpt")
        let legacy = h.reachable && (h.source.contains("openai-api-key") || h.source.contains("OPENAI_API_KEY"))
        return Card("接入的智能体") {
            VStack(alignment: .leading, spacing: Tok.Sp.s) {
                HStack(spacing: Tok.Sp.s) {
                    IconTile(symbol: "bubble.left.and.bubble.right", highlighted: h.ok)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("ChatGPT").font(Tok.F.title)
                        Text(legacy ? "当前服务使用独立计费的 OpenAI API" :
                            (missing ? "需要安装官方 Codex 客户端" :
                                (h.verification == "signed_in" ? "已登录 · \(h.source)" : "通过 Codex 使用 ChatGPT 账号")))
                            .font(Tok.F.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                if let progress = model.accountProgress {
                    HStack {
                        LoadingRow(text: progress)
                        Spacer(minLength: 0)
                        ActionButton("取消") { model.cancelChatGPTSetup() }
                    }
                } else if busy {
                    LoadingRow(text: "正在确认服务状态…")
                } else if h.conflict {
                    InlineFailure(message: "端口 8644 已被占用，请释放端口后重试。")
                } else {
                    if let error = model.serviceErrors["chatgpt"] {
                        InlineFailure(message: error)
                    }
                    if !h.reachable {
                        Text(missing ? "安装到 ~/.config/pier/tools 后自动启动服务。" : "启动时检查账号。已登录即可使用，无需另配 OpenAI 密钥。")
                            .font(Tok.F.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else if missing || needsLogin {
                        Text(missing ? "安装后自动重新连接。" : (h.verification == "wrong_login" ? "Codex 当前使用其他登录方式。" : "登录后将自动读取模型目录。"))
                            .font(Tok.F.caption).foregroundStyle(.secondary)
                        PrimaryActionButton(missing ? "安装并连接" : "登录 ChatGPT") {
                            model.prepareChatGPT(install: missing)
                        }
                    } else if phase == .loading {
                        LoadingRow(text: "正在读取模型目录…")
                    } else if let error = h.credentialError ?? stats?.models_error {
                        InlineFailure(message: error) { model.refreshChatGPT() }
                    } else if phase == .failed {
                        InlineFailure(message: "无法读取服务统计，请核对本机密钥后重试。") { model.refreshChatGPT() }
                    } else if let models = stats?.models {
                        if models.isEmpty {
                            InlineFailure(message: "账号未返回可用模型，请检查权限。") { model.refreshChatGPT() }
                        } else {
                            Text("目录列出 \(models.count) 个模型，实际权限以调用结果为准。")
                                .font(Tok.F.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }

    /// 身份卡：谁、在哪、登录了没、暴露了没。这是详情页的视觉中心。
    private func identityCard(_ agent: AgentFinding) -> some View {
        let running = model.health(for: agent.id).reachable
        let agentState = HealthState.resolve(model.health(for: agent.id))
        return Card("接入的智能体") {
            HStack(alignment: .center, spacing: Tok.Sp.m) {
                IconTile(symbol: agent.symbol, highlighted: running)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: Tok.Sp.s) {
                        Text(agent.name)
                            .font(WinTok.display)
                        Pill(text: agent.pillText, emphasis: agent.pillEmphasis,
                             symbol: agent.pillSymbol)
                    }
                    Text(agent.blurb)
                        .font(Tok.F.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: Tok.Sp.s)
                Pill(text: agentState.text, emphasis: agentState.emphasis, symbol: agentState.symbol)
            }
            .padding(.bottom, Tok.Sp.xs)

            Divider().opacity(0.35)

            KeyValueRow(label: "安装位置", value: agent.detail, mono: true, labelWidth: 88)
            KeyValueRow(label: "本机配置",
                        value: agent.login ?? "无法判断",
                        emphasis: agent.login == "发现配置" ? nil : .strong,
                        labelWidth: 88)
            KeyValueRow(label: "桥接服务",
                        value: running ? "运行中 · \(BridgeServices.spec(for: agent.id)?.baseURL ?? "")" : "已停止",
                        emphasis: running ? nil : .strong,
                        labelWidth: 88)
        }
    }

    /// 接入信息：Base URL / API Key / 模型名，全部就地复制。
    private func endpointCard(_ agent: AgentFinding) -> some View {
        Card("客户端接入信息", trailing: {
            // 整组接入信息一次复制走，放在卡片右上角；样式与其它 ActionButton 一致
            ActionButton("复制完整配置", symbol: "doc.on.doc", disabled: defaultModel(for: agent.id) == "—" || !model.keyExists) {
                model.copyFullConfig(for: agent.id)
            }
        }) {
            VStack(alignment: .leading, spacing: Tok.Sp.s) {
                copyableRow(label: "Base URL",
                            value: (BridgeServices.spec(for: agent.id)?.baseURL ?? bridgeURL) + "/v1",
                            tag: "detail-url",
                            copyLabel: "复制 Base URL") {
                    model.copyBaseURLTagged("detail-url", agentID: agent.id)
                }
                copyableRow(label: "本机密钥",
                            value: model.keyExists ? model.keyMask : "尚未生成",
                            tag: "detail-key",
                            copyLabel: "复制 API Key") {
                    model.copyKeyTagged("detail-key")
                }
                KeyValueRow(label: "默认模型", value: defaultModel(for: agent.id), mono: true, labelWidth: 88)
                KeyValueRow(label: "协议", value: "OpenAI 兼容（/v1/chat/completions）",
                            labelWidth: 88)
                if !model.keyExists {
                    ActionButton("生成本机密钥") { model.resetAPIKey() }
                }
                Text(agent.id == "chatgpt" ? "本机密钥由 Pier 自动生成。最近 20 条请求仅记录运行信息，不保存对话正文。" : "请将本机地址和密钥填入客户端。模型目录见「模型」页。")
                    .font(Tok.F.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func copyableRow(label: String, value: String, tag: String,
                             copyLabel: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: Tok.Sp.s) {
            Text(label)
                .font(Tok.F.body)
                .foregroundStyle(.secondary)
                .frame(width: 88, alignment: .leading)
            Text(value)
                .font(Tok.F.mono)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            CopyIconButton(model: model, tag: tag, label: copyLabel, action: action)
            Spacer(minLength: 0)
        }
    }

    /// 这个智能体自己的运维动作。每个智能体有独立的服务进程与端口，
    /// 停止/启动只影响它自己。
    private func agentMaintenanceCard(_ agent: AgentFinding) -> some View {
        Card("桥接服务") {
            VStack(alignment: .leading, spacing: Tok.Sp.m) {
                let spec = BridgeServices.spec(for: agent.id)
                let running = model.health(for: agent.id).reachable
                // 状态、启停、重启是同一个服务的生命周期，合并成一行表达，
                // 不再拆成两行各说一遍。
                HStack(alignment: .center, spacing: Tok.Sp.m) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: Tok.Sp.s) {
                            Text("服务状态")
                                .font(Tok.F.body)
                            Pill(text: running ? "运行中" : "已停止",
                                 emphasis: running ? .quiet : .strong)
                        }
                        Text(running
                             ? "\(spec?.baseURL ?? "本机")/v1 · 与其他智能体互不影响"
                             : "已停止，客户端暂时无法调用；配置与密钥都保留")
                            .font(Tok.F.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: Tok.Sp.s)
                    if agent.id == "chatgpt" && model.accountProgress != nil {
                        ProgressView().controlSize(.small)
                    } else if model.transitioning.contains(agent.id) {
                        ProgressView().controlSize(.small)
                        Text("正在确认…").font(Tok.F.caption)
                    } else if running {
                        ActionButton("停止", symbol: "stop.circle") {
                            model.stopService(for: agent.id)
                        }
                        ActionButton("重启", symbol: "arrow.clockwise") {
                            model.restartService(for: agent.id)
                        }
                    } else {
                        PrimaryActionButton(agent.id == "chatgpt" && CodexClient.path == nil ? "安装并启动" : "启动",
                                            symbol: "play.circle", disabled: model.health(for: agent.id).conflict) {
                            model.startService(for: agent.id)
                        }
                    }
                }
                Divider().opacity(0.25)
                if agent.id != "chatgpt", let message = model.serviceErrors[agent.id] {
                    InlineFailure(message: message)
                }
                settingRow(title: "打开服务日志",
                          detail: "查看服务启动信息与错误日志。") {
                    ActionButton("打开日志") { model.openLogs(for: agent.id) }
                }
            }
        }
    }

    // ---------------------------------------------------------- 凭据

    private var credentialPage: some View {
        let h = model.health(for: model.focusedAgentID)
        let agentState = HealthState.resolve(h)
        return VStack(alignment: .leading, spacing: WinTok.Sp.m) {
            bridgeScopeBanner
            if model.focusedAgentID == "chatgpt" {
                chatGPTConnectionCard
                if !h.reachable && model.accountProgress == nil && !model.transitioning.contains("chatgpt") {
                    PrimaryActionButton(CodexClient.path == nil ? "安装并启动" : "启动", symbol: "play.circle", disabled: h.conflict) {
                        model.startService(for: "chatgpt")
                    }
                }
            } else {
            Card("当前智能体的上游凭据") {
                VStack(alignment: .leading, spacing: Tok.Sp.s) {
                    KeyValueRow(label: "来源",
                                value: h.reachable ? h.source : "—",
                                mono: true, labelWidth: 72)
                    KeyValueRow(label: "到期", value: Fmt.expiry(h.expiresAtMs),
                                mono: true, emphasis: expiryEmphasis, labelWidth: 72)
                    KeyValueRow(label: "状态",
                                value: upstreamStatusText,
                                emphasis: h.ok ? .quiet : .strong, labelWidth: 72)
                    if agentState == .expiringSoon || agentState == .credentialBroken || agentState == .down {
                        InlineFailure(message: agentState.detail)
                    }
                    Text("Pier 只为当前已桥接的智能体读取这份凭据用于签名请求，不会复制、上传或改写它。")
                        .font(Tok.F.caption)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            }

            // 请求路径和密钥是客户端接入时要填在一起的两样东西，放同一张卡里，
            // 都用同样的复制图标，避免把它们拆到两处找。
            Card("客户端接入", trailing: {
                // 重新生成是这张卡的主操作，放右上角；样式与其它 ActionButton 一致
                ActionButton("重新生成", symbol: "arrow.triangle.2.circlepath") {
                    model.requestReset()
                }
            }) {
                VStack(alignment: .leading, spacing: Tok.Sp.m) {
                    HStack(spacing: Tok.Sp.s) {
                        Text("请求路径")
                            .font(Tok.F.body)
                            .foregroundStyle(.secondary)
                            .frame(width: 72, alignment: .leading)
                        Text(model.focusedBaseURL + "/v1")
                            .font(Tok.F.mono)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        CopyIconButton(model: model, tag: "cred-url", label: "复制请求路径") {
                            model.copyBaseURLTagged("cred-url", agentID: model.focusedAgentID)
                        }
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: Tok.Sp.s) {
                        Text("API Key")
                            .font(Tok.F.body)
                            .foregroundStyle(.secondary)
                            .frame(width: 72, alignment: .leading)
                        Text(model.keyExists ? model.keyMask : "尚未生成")
                            .font(Tok.F.mono)
                            .foregroundStyle(model.keyExists ? .primary : .secondary)
                            .textSelection(.enabled)
                            .lineLimit(1)
                        CopyIconButton(model: model, tag: "cred-key", label: "复制 API Key") {
                            model.copyKeyTagged("cred-key")
                        }
                        Spacer(minLength: 0)
                    }
                    Text("请求路径与密钥都在本机；密钥只保存在 \(apiKeyPath)（0600，仅本人可读），界面只显示掩码，完整值只能通过复制拿到。重新生成会让旧 Key 立即失效。")
                        .font(Tok.F.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// 桥接范围提示：明确「这一页的凭据属于当前已桥接的那一个智能体」，
    /// 而不是暗示 app 只服务某一个 agent。后续多接入时这里可扩展成选择器。
    /// 多智能体切换条：凭据 / 模型 / 请求页都跟随「聚焦」的智能体。
    private var bridgeScopeBanner: some View {
        HStack(spacing: Tok.Sp.s) {
            Image(systemName: "square.stack.3d.up")
                .font(.system(size: Tok.Size.iconS, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("查看")
                .font(Tok.F.caption)
                .foregroundStyle(.secondary)
            Picker("", selection: Binding(
                get: { model.focusedAgentID },
                set: { model.focus($0) }
            )) {
                ForEach(BridgeServices.all, id: \.id) { spec in
                    Text(spec.name).tag(spec.id)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            let running = model.health(for: model.focusedAgentID).reachable
            Pill(text: running ? "运行中" : "已停止", emphasis: running ? .quiet : .strong)
            Spacer(minLength: 0)
        }
        .padding(Tok.Sp.m)
        .background(RoundedRectangle(cornerRadius: Tok.R.card, style: .continuous)
            .fill(Color.primary.opacity(Tok.Fill.track)))
    }

    private var upstreamStatusText: String {
        let h = model.health(for: model.focusedAgentID)
        if !h.reachable { return "无法读取（服务未运行）" }
        guard let days = h.expiresInDays else {
            return h.ok ? "有效" : "异常"
        }
        if days < 0 { return "已过期 \(Int(-days)) 天" }
        if days < 3 { return "有效，\(String(format: "%.1f", days)) 天后到期" }
        return "有效"
    }

    // ---------------------------------------------------------- 模型

    private var modelsPage: some View {
        VStack(alignment: .leading, spacing: WinTok.Sp.m) {
            // 每个已桥接智能体的模型各成一张卡：两个都开着时，两边的模型都能看到，
            // 不会再只显示 TeleAgent 的。
            ForEach(BridgeServices.all, id: \.id) { spec in
                let running = model.health(for: spec.id).reachable
                // 服务没在跑就一律不算「有实时模型」，即使缓存里还留着上一次的统计。
                let hasLive = running && model.stats(for: spec.id)?.models != nil
                let items = liveModels(for: spec.id)
                let dflt = defaultModel(for: spec.id)
                let expanded = model.expandedModels.contains(spec.id)
                Card("\(spec.name) · 模型目录") {
                    VStack(alignment: .leading, spacing: 0) {
                        // 整行可点：点一下展开清单、再点收起
                        Button {
                            if hasLive { model.toggleModels(spec.id) }
                        } label: {
                            HStack(spacing: Tok.Sp.s) {
                                if hasLive {
                                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                        .font(.system(size: Tok.Size.iconXS, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 12)
                                }
                                Pill(text: running ? "API 运行中" : "API 已停止",
                                     emphasis: running ? .quiet : .strong)
                                Text(hasLive ? "共 \(items.count) 个模型" : (running ? (model.statsPhase(for: spec.id) == .loading ? "读取中" : "暂无目录") : "未连接"))
                                    .font(Tok.F.caption)
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: 0)
                                Text(spec.baseURL + "/v1")
                                    .font(Tok.F.mono)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, Tok.Sp.xs)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!hasLive)
                        .help(hasLive ? (expanded ? "收起模型清单" : "展开模型清单") : "")

                        if hasLive, let source = model.stats(for: spec.id)?.models_source, source != "upstream" {
                            Text(source == "fallback" ? "实时目录读取失败，以下为内置参考，未验证当前账号权限。" : "内置模型目录，实际权限以调用结果为准。")
                                .font(Tok.F.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if spec.id == "chatgpt" && running && !model.health(for: spec.id).ok {
                            chatGPTConnectionCard.padding(.top, Tok.Sp.s)
                        } else if let issue = model.stats(for: spec.id)?.models_error, running {
                            InlineFailure(message: issue) { model.refresh(refreshStats: true) }
                        } else if running && model.statsPhase(for: spec.id) == .failed {
                            InlineFailure(message: "无法读取目录，请检查本机密钥或服务状态。") { model.refresh(refreshStats: true) }
                        } else if !hasLive {
                            // 服务没起来时不去猜模型列表，避免把示例数据当成真的
                            Text(running
                                 ? "正在读取模型目录…"
                                 : "启动这个智能体的 API 服务后，这里会列出它的完整模型目录。")
                                .font(Tok.F.caption)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, Tok.Sp.s)
                        } else if items.isEmpty {
                            Text("上游没有返回可用模型。")
                                .font(Tok.F.caption)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, Tok.Sp.s)
                        } else if expanded {
                            Divider().opacity(0.35)
                            if spec.id == "chatgpt" {
                                Text(model.health(for: spec.id).verification == "signed_in"
                                    ? "来源为 \(model.health(for: spec.id).source)，显示该客户端列出的可选模型。"
                                    : "该目录由当前连接返回，对话权限以实际调用为准。")
                                    .font(Tok.F.caption).foregroundStyle(.secondary)
                            }
                            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                                if index > 0 { Divider().opacity(0.2) }
                                HStack(alignment: .center, spacing: Tok.Sp.m) {
                                    if let name = item.display_name, name != item.id {
                                        Text(name).font(Tok.F.body).frame(width: 132, alignment: .leading)
                                    }
                                    Text(item.id)
                                        .font(Tok.F.mono)
                                        .textSelection(.enabled)
                                        .foregroundStyle(.secondary)
                                    if item.id == dflt {
                                        Pill(text: "默认", emphasis: .normal)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.vertical, Tok.Sp.xs + 2)
                            }
                        }
                    }
                }
            }

            Card("桥接限制") {
                VStack(spacing: Tok.Sp.s) {
                    KeyValueRow(label: "流式", value: "支持 SSE，ChatGPT 账号模式按整条消息返回", labelWidth: 96)
                    KeyValueRow(label: "工具调用", value: "ChatGPT 账号模式仅支持文本，其他服务取决于模型", labelWidth: 96)
                    KeyValueRow(label: "并发", value: "串行 · 1 个请求", labelWidth: 96)
                    KeyValueRow(label: "最小间隔", value: "默认 1500ms，以服务实际配置为准", labelWidth: 96)
                }
            }
        }
    }

    // ---------------------------------------------------------- 请求

    /// 请求页聚合所有已桥接智能体的记录（各服务各留最近 20 条），
    /// 按时间倒序合并，并用「智能体」列标明来源。
    private var mergedRecent: [RequestEntry] {
        var all: [RequestEntry] = []
        for spec in BridgeServices.all {
            if let st = model.stats(for: spec.id) { all.append(contentsOf: st.recent) }
        }
        return all.sorted { $0.at > $1.at }
    }

    private var mergedLoading: Bool {
        BridgeServices.all.contains { model.statsPhase(for: $0.id) == .loading }
    }

    private var requestsPage: some View {
        VStack(alignment: .leading, spacing: WinTok.Sp.m) {
            let recents = mergedRecent
            Card("最近请求", trailing: {
                if mergedLoading {
                    ProgressView().controlSize(.mini)
                }
            }) {
                VStack(spacing: 0) {
                    tableHeader
                    Divider().opacity(0.35)
                    tableBody(recents)
                }
            }

            if !recents.isEmpty {
                let total = BridgeServices.all.reduce(0) { $0 + (model.stats(for: $1.id)?.requests.total ?? 0) }
                let errors = BridgeServices.all.reduce(0) { $0 + (model.stats(for: $1.id)?.requests.errors ?? 0) }
                let avg = recents.isEmpty ? 0 : recents.reduce(0) { $0 + $1.ms } / Double(recents.count)
                HStack(spacing: Tok.Sp.l) {
                    metaItem("共 \(total) 次")
                    metaItem("失败 \(errors)")
                    metaItem("平均 \(Fmt.duration(avg))")
                    Spacer(minLength: 0)
                    Text("每个智能体各保留最近 20 条，重启服务后仍保留")
                        .font(Tok.F.caption)
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, Tok.Sp.xs)
            }
        }
    }

    private func metaItem(_ text: String) -> some View {
        Text(text)
            .font(Tok.F.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
    }

    private func averageMs(_ stats: BridgeStats) -> Double {
        guard !stats.recent.isEmpty else { return 0 }
        return stats.recent.reduce(0) { $0 + $1.ms } / Double(stats.recent.count)
    }

    /// 请求来源的展示名。老记录没有 provider 字段时回退到当前已桥接智能体。
    private func providerName(_ entry: RequestEntry) -> String {
        guard let p = entry.provider, !p.isEmpty else {
            return model.activeAgent?.name ?? "桥接"
        }
        return BridgeServices.spec(for: p)?.name ?? (p == "deepseek-harness" ? "DeepSeek Harness" : p)
    }

    /// 表格列宽：时间/智能体/模型在左（内容组），流式/状态/耗时在右（指标组），
    /// 中间用弹性空白分隔——这样表格撑满卡片宽度，指标列又天然右对齐可比。
    private var tableHeader: some View {
        HStack(spacing: Tok.Sp.s) {
            Color.clear.frame(width: 10, height: 1)
            headerCell("时间", width: 56, align: .leading)
            headerCell("智能体", width: 70, align: .leading)
            Text("模型").font(Tok.F.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            headerCell("流式", width: 30, align: .trailing)
            headerCell("状态", width: 40, align: .trailing)
            headerCell("耗时", width: 56, align: .trailing)
        }
        .padding(.horizontal, Tok.Sp.xs)
        .padding(.vertical, Tok.Sp.xs)
    }

    private func headerCell(_ text: String, width: CGFloat,
                            align: Alignment) -> some View {
        Text(text)
            .font(Tok.F.caption)
            .foregroundStyle(.secondary)
            .frame(width: width, alignment: align)
    }

    @ViewBuilder
    private func tableBody(_ recents: [RequestEntry]) -> some View {
        if recents.isEmpty, mergedLoading {
            VStack(spacing: 0) {
                ForEach(0..<3, id: \.self) { _ in
                    HStack(spacing: Tok.Sp.s) {
                        RoundedRectangle(cornerRadius: Tok.R.bar)
                            .fill(Color.primary.opacity(Tok.Fill.control))
                            .frame(width: 56, height: 9)
                        RoundedRectangle(cornerRadius: Tok.R.bar)
                            .fill(Color.primary.opacity(Tok.Fill.control))
                            .frame(width: 90, height: 9)
                        Spacer(minLength: 0)
                        RoundedRectangle(cornerRadius: Tok.R.bar)
                            .fill(Color.primary.opacity(Tok.Fill.control))
                            .frame(width: 30, height: 9)
                    }
                    .frame(height: 30)
                }
            }
            .padding(.vertical, Tok.Sp.xs)
        } else if recents.isEmpty, BridgeServices.all.contains(where: { model.statsPhase(for: $0.id) == .failed }) {
            InlineFailure(message: "读不到运行统计。服务可能刚重启，或本机密钥已失效。") {
                model.refresh(refreshStats: true)
            }
            .padding(.vertical, Tok.Sp.m)
        } else if recents.isEmpty {
            EmptyStateBlock(
                symbol: "tray",
                title: "还没有请求",
                message: "这里记录来源、模型、状态和耗时。ChatGPT 不保存对话正文。请先在客户端配置已启动的服务。",
                actionTitle: model.panelStats == nil ? "查看智能体" : "复制完整配置",
                action: { if model.panelStats == nil { model.page = .agents } else { model.copyFullConfig(for: model.panelAgentID) } })
        } else {
            ForEach(recents) { entry in
                requestRow(entry)
            }
        }
    }

    private func requestRow(_ entry: RequestEntry) -> some View {
        let expanded = model.expandedRequestID == entry.id
        let hasDetail = entry.provider == "chatgpt" || entry.request != nil || entry.response != nil || entry.error != nil
        return VStack(spacing: 0) {
            Button {
                if hasDetail { model.toggleRequest(entry.id) }
            } label: {
                HStack(spacing: Tok.Sp.s) {
                    // 展开指示：有详情（请求/返回/报错）时才有箭头
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: Tok.Size.iconXXS, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 10)
                        .opacity(hasDetail ? 1 : 0)
                    Text(Fmt.clock(entry.date))
                        .frame(width: 56, alignment: .leading)
                        .foregroundStyle(.secondary)
                    Text(providerName(entry))
                        .frame(width: 70, alignment: .leading)
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                    Text(entry.model)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(entry.stream == true ? "是" : "否")
                        .frame(width: 30, alignment: .trailing)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 4) {
                        // 单色编码：失败=实心圆，成功=空心圆；配合字重与颜色深浅
                        Circle()
                            .fill(entry.failed ? Color.primary : Color.clear)
                            .overlay(Circle().strokeBorder(
                                entry.failed ? Color.clear : Color.primary.opacity(0.45),
                                lineWidth: 1))
                            .frame(width: 5, height: 5)
                        // 同上：状态码要用原样数字，不要被本地化成带分组的格式
                        Text(String(entry.status))
                            .fontWeight(entry.failed ? .semibold : .regular)
                            .foregroundStyle(entry.failed ? .primary : .secondary)
                    }
                    .frame(width: 40, alignment: .trailing)
                    Text(Fmt.duration(entry.ms))
                        .frame(width: 56, alignment: .trailing)
                        .foregroundStyle(.secondary)
                }
                .font(Tok.F.mono)
                .padding(.vertical, 7)
                .padding(.horizontal, Tok.Sp.xs)
                .background(HoverBackground(resting: 0, hovering: 0.035, radius: Tok.R.control))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(hasDetail ? (expanded ? "收起请求详情" : "查看请求详情") : "")

            if let error = entry.error, !error.isEmpty, !expanded {
                HStack(alignment: .top, spacing: Tok.Sp.s) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: Tok.Size.iconXS))
                        .foregroundStyle(.primary)
                        .padding(.top, 1)
                    Text(error)
                        .font(Tok.F.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Tok.Sp.xs)
                .padding(.bottom, Tok.Sp.s)
            }

            if expanded { requestDetail(entry) }
        }
    }

    @ViewBuilder
    private func requestDetail(_ entry: RequestEntry) -> some View {
        VStack(alignment: .leading, spacing: Tok.Sp.m) {
            if entry.provider == "chatgpt" {
                Text("模型 \(entry.model) · 仅保存运行信息，不保存对话正文。")
                    .font(Tok.F.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let req = entry.request, let msgs = req.messages, !msgs.isEmpty {
                detailBlock("请求") {
                    VStack(alignment: .leading, spacing: Tok.Sp.s) {
                        ForEach(Array(msgs.enumerated()), id: \.offset) { _, m in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(m.role)
                                    .font(Tok.F.caption)
                                    .foregroundStyle(.secondary)
                                Text(m.content)
                                    .font(Tok.F.mono)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }
            if let resp = entry.response {
                if let text = resp.content, !text.isEmpty {
                    detailBlock("返回") {
                        Text(text)
                            .font(Tok.F.mono)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let reasoning = resp.reasoning, !reasoning.isEmpty {
                    detailBlock("思考过程") {
                        Text(reasoning)
                            .font(Tok.F.mono)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let err = resp.error, !err.isEmpty {
                    detailBlock("错误") {
                        Text(err)
                            .font(Tok.F.mono)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else if let err = entry.error, !err.isEmpty {
                detailBlock("错误") {
                    Text(err)
                        .font(Tok.F.mono)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let usage = entry.response?.usage {
                HStack(spacing: Tok.Sp.l) {
                    if let p = usage.prompt_tokens { metaItem("输入 \(p) tokens") }
                    if let c = usage.completion_tokens { metaItem("输出 \(c) tokens") }
                    if let t = usage.total_tokens { metaItem("合计 \(t) tokens") }
                    Spacer(minLength: 0)
                }
            }
            if entry.provider != "chatgpt" && entry.request == nil && entry.response == nil && entry.error == nil {
                Text("这条记录没有保存请求/返回详情（可能是旧版本服务写入的）。")
                    .font(Tok.F.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, Tok.Sp.xs + 10)
        .padding(.vertical, Tok.Sp.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Tok.R.control, style: .continuous)
                .fill(Color.primary.opacity(Tok.Fill.track))
        )
        .padding(.horizontal, Tok.Sp.xs)
        .padding(.bottom, Tok.Sp.s)
    }

    private func detailBlock<Content: View>(_ title: String,
                                            @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Tok.Sp.xs) {
            Text(title)
                .font(Tok.F.caption)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // ---------------------------------------------------------- 设置

    private var settingsPage: some View {
        VStack(alignment: .leading, spacing: WinTok.Sp.m) {
            // 设置页只做「现状概览 + 跳到该去的页面」，不再重复放业务操作按钮。
            // 服务的启停在智能体详情页，密钥在凭据页，模型在模型页——各归其位。
            Card("桥接服务") {
                VStack(alignment: .leading, spacing: Tok.Sp.s) {
                    HStack(spacing: Tok.Sp.s) {
                        Pill(text: anyServiceRunning ? "有服务在运行" : "全部已停止",
                             emphasis: anyServiceRunning ? .quiet : .strong)
                        Spacer(minLength: 0)
                    }
                    ForEach(BridgeServices.all, id: \.id) { spec in
                        let running = model.health(for: spec.id).reachable
                        Button {
                            model.showAgentDetail(spec.id)
                        } label: {
                            HStack(spacing: Tok.Sp.s) {
                                Image(systemName: running ? "circle.fill" : "circle")
                                    .font(.system(size: 7))
                                    .foregroundStyle(.secondary)
                                Text(spec.name)
                                    .font(Tok.F.body)
                                    .foregroundStyle(.primary)
                                Text(running ? "运行中" : "已停止")
                                    .font(Tok.F.caption)
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: 0)
                                Text(spec.baseURL + "/v1")
                                    .font(Tok.F.mono)
                                    .foregroundStyle(.tertiary)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: Tok.Size.iconXXS, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("打开 \(spec.name) 详情页启停服务")
                    }
                    Text("启动 / 停止服务请到对应智能体的详情页。")
                        .font(Tok.F.caption)
                        .foregroundStyle(.tertiary)
                }
            }

            Card("外观") {
                HStack(alignment: .center, spacing: Tok.Sp.m) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("在 Dock 中显示图标")
                            .font(Tok.F.body)
                        Text("关掉后只保留菜单栏图标，Dock 与 ⌘Tab 里都不再出现。")
                            .font(Tok.F.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: Tok.Sp.s)
                    MonoToggle(isOn: model.showInDock, label: "在 Dock 中显示图标") {
                        model.showInDock.toggle()
                    }
                }
            }

            Card("关于") {
                VStack(spacing: Tok.Sp.s) {
                    KeyValueRow(label: "版本", value: versionText, mono: true, labelWidth: 88)
                    KeyValueRow(label: "配置文件", value: confDir, mono: true, labelWidth: 88)
                    KeyValueRow(label: "限流", value: limitText, labelWidth: 88)
                    KeyValueRow(label: "监听范围", value: "仅本机回环，外部设备无法访问", labelWidth: 88)
                }
            }

            HStack {
                ActionButton("退出 Pier") { model.quit() }
                Spacer(minLength: 0)
            }
            .padding(.top, Tok.Sp.xs)
        }
    }



    private func settingRow<Accessory: View>(title: String, detail: String,
                                             @ViewBuilder accessory: () -> Accessory) -> some View {
        HStack(alignment: .center, spacing: Tok.Sp.m) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Tok.F.body)
                Text(detail)
                    .font(Tok.F.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Tok.Sp.s)
            accessory()
        }
    }

    // ---------------------------------------------------------- 派生状态

    // 侧栏与扫描摘要反映所有服务，单个服务的状态由详情页单独显示。
    private var state: HealthState { HealthState.resolve(model.iconHealth) }

    private var bridgedAgentText: String {
        model.bridgedAgents.first?.name ?? "—"
    }

    /// 到期紧迫度：跟随聚焦智能体。KeyValueRow 只取前景色，`.inverted`
    /// 在浅色背景上会看不见，所以过期也用 `.strong`。
    private var expiryEmphasis: Emphasis? {
        guard let days = model.health(for: model.focusedAgentID).expiresInDays else { return nil }
        if days < 0 { return .strong }
        if days < 3 { return .strong }
        return nil
    }

    private func liveModels(for id: String) -> [BridgeStats.WireModel] {
        model.stats(for: id)?.models ?? []
    }

    /// 只认实时统计里的默认模型；服务没在跑就显示「—」，
    /// 不再回退到静态列表（否则服务停着也会编出一个 chat-pro / auto）。
    private func defaultModel(for id: String) -> String {
        guard model.health(for: id).reachable else { return "—" }
        guard let value = model.stats(for: id)?.default_model, !value.isEmpty else { return "—" }
        return value
    }

    private var defaultModel: String { defaultModel(for: model.focusedAgentID) }

    private var portText: String {
        String(URL(string: bridgeURL)?.port ?? 8642)
    }

    private var totalText: String {
        guard let stats = model.stats else { return "—" }
        return "\(stats.requests.total)"
    }

    private var errorsText: String {
        guard let stats = model.stats else { return "—" }
        return "\(stats.requests.errors)"
    }

    private var queueText: String {
        guard let stats = model.stats else { return "—" }
        return stats.requests.pending == 0 ? "空闲" : "\(stats.requests.pending) 个"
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
        guard let stats = model.stats else { return "并发 1 · 间隔 ≥1500ms" }
        return "并发 \(stats.rate.concurrency) · 间隔 ≥\(stats.rate.min_interval_ms)ms"
    }

    /// 任意一个桥接服务在跑就算「运行中」。
    private var anyServiceRunning: Bool {
        BridgeServices.all.contains { model.health(for: $0.id).reachable }
    }

    private var processText: String {
        let running = BridgeServices.all.filter { model.health(for: $0.id).reachable }.map { $0.name }
        if running.isEmpty { return "全部已停止" }
        return running.joined(separator: " · ") + " 运行中"
    }

    private var versionText: String {
        if let bundle = Bundle.main.infoDictionary,
           let short = bundle["CFBundleShortVersionString"] as? String {
            let build = bundle["CFBundleVersion"] as? String
            return build.map { "v\(short) (\($0))" } ?? "v\(short)"
        }
        return "开发构建"
    }
}

/// 智能体图标瓦片：统一 28×28 底板，保证列表左缘严格对齐。
struct IconTile: View {
    let symbol: String
    /// 是否是「当前接入的那个」——单色下用实心反白表示选中，而不是用蓝色
    var highlighted = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: Tok.Size.icon))
            .foregroundStyle(highlighted ? Color(nsColor: .windowBackgroundColor) : Color.secondary)
            .frame(width: WinTok.Size.iconTile, height: WinTok.Size.iconTile)
            .background(
                RoundedRectangle(cornerRadius: Tok.R.control, style: .continuous)
                    .fill(highlighted ? Color.primary : Color.primary.opacity(Tok.Fill.control))
            )
    }
}

/// 品牌标记：一段开口朝右的圆弧 + 一个端点圆点（就是 App 图标那个「栈桥拱 + 桥头灯」）。
///
/// 几何比例直接取自 App 图标（512 视口：圆心 236,256、半径 123、线宽 34、点 398,256/r18），
/// 所以侧边栏、引导页和 Dock 里的图标是同一个形。
///
/// `filled` 用于引导页那种「当图标用」的场景：反白处理（实心方块 + 背景色图形），
/// 纯灰度，不引入图标里的米白与墨绿，免得彩色渗进界面。
struct PierMark: View {
    var filled = false

    private let arcCenter = CGPoint(x: 0.461, y: 0.5)
    private let arcRadius: CGFloat = 0.21875  // 112 / 512
    private let arcWidth: CGFloat = 0.1016    // 52 / 512
    private let dotCenter = CGPoint(x: 0.8008, y: 0.5)  // 410 / 512
    private let dotRadius: CGFloat = 0.0469   // 24 / 512

    var body: some View {
        GeometryReader { geo in
            let s = min(geo.size.width, geo.size.height)
            let fg = filled ? Color(nsColor: .windowBackgroundColor) : Color.primary
            ZStack {
                if filled {
                    RoundedRectangle(cornerRadius: s * 0.219, style: .continuous)
                        .fill(Color.primary)
                }
                Path { path in
                    let c = CGPoint(x: arcCenter.x * s, y: arcCenter.y * s)
                    path.addArc(center: c,
                                radius: arcRadius * s,
                                startAngle: .degrees(-30),
                                endAngle: .degrees(30),
                                clockwise: true)
                }
                .stroke(fg,
                        style: StrokeStyle(lineWidth: arcWidth * s, lineCap: .butt))
                Circle()
                    .fill(fg)
                    .frame(width: dotRadius * 2 * s, height: dotRadius * 2 * s)
                    .position(x: dotCenter.x * s, y: dotCenter.y * s)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - 引导界面（P0 欢迎 / P1 扫描 / P2 结果 / P3 暴露配置）
//
// 设计约束（docs/ui-flow.md §1）：一屏一事、进度可见、可恢复、图标承载高频动作。
// 引导态固定 560×520（与设计稿一致，v1.4.0 实现里误写成 560×560，此处修正）。

struct OnboardView: View {
    @ObservedObject var model: BridgeModel

    private let width: CGFloat = onboardSize.width
    private let height: CGFloat = onboardSize.height

    var body: some View {
        VStack(spacing: 0) {
            content
            footer
        }
        .frame(width: width, height: height)
        .background(Color(nsColor: .windowBackgroundColor))
        // ui-flow §9：页面间 200ms crossfade，不滑动整窗
        .animation(.easeInOut(duration: 0.2), value: model.onStage)
    }

    /// 引导的四个阶段高度不同：只有 P3 配置页可能超过一屏，需要滚动；
    /// 其余三屏内容都短，垂直居中才不至于在 520pt 里飘在顶部。
    @ViewBuilder
    private var content: some View {
        if model.onStage == .config {
            ScrollView(.vertical, showsIndicators: false) {
                configPage
                    .padding(.horizontal, WinTok.Sp.l)
                    .padding(.top, WinTok.Sp.l)
                    .padding(.bottom, Tok.Sp.m)
                    .transition(.opacity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Group {
                switch model.onStage {
                // 列表型页面顶部对齐，欢迎页居中——两种页面视觉重心不同
                case .scanning:
                    scanningPage
                        .padding(.horizontal, WinTok.Sp.l)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .padding(.top, WinTok.Sp.l)
                case .results:
                    ScrollView {
                        resultsPage
                            .padding(.horizontal, WinTok.Sp.l)
                            .padding(.vertical, WinTok.Sp.l)
                    }
                default:
                    emptyPage
                        .padding(.horizontal, WinTok.Sp.l)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .transition(.opacity)
        }
    }

    // ---------------------------------------------------------- P0 欢迎

    private var emptyPage: some View {
        VStack(spacing: 0) {
            PierMark(filled: true)
                .frame(width: 88, height: 88)
            Text("欢迎使用 Pier")
                .font(WinTok.display)
                .padding(.top, WinTok.Sp.l)
            Text("把本机各类智能体的能力，桥接成一行标准 OpenAI 接口。\n先看看这台机器上已经有什么。")
                .font(Tok.F.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, Tok.Sp.s)
            PrimaryActionButton("扫描本机智能体", symbol: "magnifyingglass", large: true) {
                model.startScan()
            }
            .keyboardShortcut(.defaultAction)
            .padding(.top, WinTok.Sp.l)
            TextLink(title: "手动添加", action: { model.useManualAdd() })
                .padding(.top, Tok.Sp.m)
        }
        .frame(maxWidth: .infinity)
    }

    // ---------------------------------------------------------- P1 扫描

    private var failedCaption: String {
        model.scanErrorText.isEmpty ? "读取本机目录时出错。" : "读取本机目录失败：\(model.scanErrorText)"
    }

    private var scanningPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Tok.Sp.s) {
                if model.scanFailed {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: Tok.Size.iconXL))
                        .foregroundStyle(.primary)
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(1.3)
                        .frame(width: 22, height: 22)
                }
                Text(model.scanFailed ? "扫描没有完成" : "正在扫描本机智能体…")
                    .font(WinTok.display)
            }
            Text(model.scanFailed
                 ? failedCaption
                 : (model.scanCaption.isEmpty ? "正在准备…" : model.scanCaption))
                .font(Tok.F.body)
                .foregroundStyle(.secondary)
                .padding(.top, Tok.Sp.s)
                .fixedSize(horizontal: false, vertical: true)
                .animation(.easeInOut(duration: 0.2), value: model.scanCaption)

            if model.scanFailed {
                Text("Pier 只做本机存在性检查，不读取这些应用的内容。确认磁盘权限后可以重试。")
                    .font(Tok.F.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, WinTok.Sp.l)
            } else if !model.findings.isEmpty {
                VStack(spacing: 0) {
                    ForEach(model.findings) { agent in
                        HStack(spacing: Tok.Sp.s) {
                            IconTile(symbol: agent.symbol)
                            Text(agent.name)
                                .font(Tok.F.body)
                            Spacer(minLength: Tok.Sp.s)
                            Pill(text: agent.pillText, emphasis: agent.pillEmphasis)
                        }
                        .frame(height: 40)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .padding(.top, WinTok.Sp.l)
                // ui-flow §9：列表行 spring(response 0.35, damping 0.8) 逐行入场
                .animation(.spring(response: 0.35, dampingFraction: 0.8), value: model.findings.count)
            }
        }
    }

    // ---------------------------------------------------------- P2 结果

    private var resultsPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: Tok.Sp.s) {
                Text(resultsTitle)
                    .font(WinTok.display)
                if !model.findings.isEmpty {
                    Text("\(model.findings.count)")
                        .font(Tok.F.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.primary.opacity(Tok.Fill.control)))
                }
            }
            Text(resultsSubtitle)
                .font(Tok.F.body)
                .foregroundStyle(.secondary)
                .padding(.top, Tok.Sp.xs)
                .fixedSize(horizontal: false, vertical: true)

            if model.findings.isEmpty {
                emptyFindingsBox
            } else {
                VStack(spacing: Tok.Sp.s) {
                    ForEach(model.findings) { agent in
                        agentRow(agent)
                    }
                }
                .padding(.top, Tok.Sp.m)
                .animation(.spring(response: 0.35, dampingFraction: 0.8), value: model.findings.count)
            }
        }
    }

    private var resultsTitle: String {
        if model.findings.isEmpty { return "没有找到可接入的智能体" }
        return "选择智能体"
    }

    private var resultsSubtitle: String {
        if model.findings.isEmpty {
            if model.scanFailed {
                return "上次扫描没有完成，先重试一次；仍然不行的话可以手动添加。"
            }
            return "Pier 是一个桥接服务：把本机智能体的能力变成标准 OpenAI 接口。装上 TeleAgent、WorkBuddy 或 DeepSeek Harness 后回来点「重新扫描」。"
        }
        if model.manualMode {
            return "这是手动指定的目标，没有做本机扫描。"
        }
        return model.finishError ?? "选择可配置的服务。ChatGPT 使用 Codex 中的账号登录。"
    }

    private var emptyFindingsBox: some View {
        VStack(alignment: .leading, spacing: Tok.Sp.m) {
            HStack(spacing: Tok.Sp.s) {
                Image(systemName: "questionmark.folder")
                    .font(.system(size: Tok.Size.iconXL + 4, weight: .light))
                    .foregroundStyle(.tertiary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("可以先装这些")
                        .font(Tok.F.body)
                    Text("下面这些智能体还没有安装记录。Pier 会持续接入更多智能体。")
                        .font(Tok.F.caption)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(Array(AgentCatalog.suggestions.prefix(4)), id: \.id) { probe in
                HStack(spacing: Tok.Sp.s) {
                    Image(systemName: probe.symbol)
                        .font(.system(size: Tok.Size.iconM))
                        .frame(width: 20)
                    Text(probe.name)
                        .font(Tok.F.body)
                    Spacer(minLength: Tok.Sp.s)
                    Text("未安装")
                        .font(Tok.F.caption)
                        .foregroundStyle(.tertiary)
                }
                .opacity(0.55)
            }
        }
        .padding(Tok.Sp.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Tok.R.card, style: .continuous)
                .fill(Color.primary.opacity(Tok.Fill.track))
        )
        .padding(.top, Tok.Sp.m)
    }

    private func agentRow(_ agent: AgentFinding) -> some View {
        let selected = model.selectedAgentID == agent.id
        return HStack(spacing: Tok.Sp.m) {
            IconTile(symbol: agent.symbol, highlighted: selected)
            rowTexts(agent)
            Spacer(minLength: Tok.Sp.s)
            Pill(text: pillText(agent), emphasis: agent.pillEmphasis, symbol: agent.pillSymbol)
            rowAffordance(agent)
        }
        .padding(.horizontal, Tok.Sp.m)
        .frame(height: Tok.Size.row)
        .background(rowFill(selected))
        .overlay(rowBorder(selected))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if agent.bridged { openFromRow(agent) } }
        .onTapGesture { model.select(agent) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(rowLabel(agent))
    }

    /// 把行拆成几个小视图：SwiftUI 的类型推导在单个巨型表达式里会超时，
    /// 拆开之后既好读，编译也快一个数量级。
    @ViewBuilder
    private func rowTexts(_ agent: AgentFinding) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(agent.name)
                .font(Tok.F.title)
            Text(agent.detail)
                .font(Tok.F.mono)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    @ViewBuilder
    private func rowAffordance(_ agent: AgentFinding) -> some View {
        Image(systemName: agent.bridged ? "chevron.right" : "minus")
            .font(.system(size: Tok.Size.iconS, weight: .semibold))
            .foregroundStyle(.secondary)
    }

    private func rowFill(_ selected: Bool) -> some View {
        RoundedRectangle(cornerRadius: Tok.R.card, style: .continuous)
            .fill(selected
                  ? Color.primary.opacity(Tok.Fill.chipStrong)
                  : Color.primary.opacity(Tok.Fill.track))
    }

    private func rowBorder(_ selected: Bool) -> some View {
        RoundedRectangle(cornerRadius: Tok.R.card, style: .continuous)
            .strokeBorder(selected ? Color.primary.opacity(0.6) : Color.clear, lineWidth: 1)
    }

    private func openFromRow(_ agent: AgentFinding) {
        model.select(agent)
        model.advanceToConfig()
    }

    private func rowLabel(_ agent: AgentFinding) -> String {
        let base = agent.name + "，" + pillText(agent)
        return agent.bridged ? base + "，可配置暴露" : base + "，暂不支持接入"
    }

    private func pillText(_ agent: AgentFinding) -> String {
        agent.pillText
    }

    // ---------------------------------------------------------- P3 暴露配置

    private var configPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Tok.Sp.xs) {
                Text("本机智能体").foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.system(size: Tok.Size.iconXXS)).foregroundStyle(.tertiary)
                Text("TeleAgent").foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.system(size: Tok.Size.iconXXS)).foregroundStyle(.tertiary)
                Text("暴露配置").foregroundStyle(.primary)
            }
            .font(Tok.F.caption)

            Text("把模型能力接到客户端")
                .font(WinTok.display)
                .padding(.top, Tok.Sp.s)
            Text("请先确认 TeleAgent 已登录，再将本机地址和密钥填入客户端。")
                .font(Tok.F.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, Tok.Sp.xs)

            Card("连接地址") {
                HStack(spacing: Tok.Sp.s) {
                    Text(bridgeURL + "/v1")
                        .font(Tok.F.mono)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: Tok.Sp.s)
                    CopyIconButton(model: model, tag: "ob-url", label: "复制 Base URL") {
                        model.copyBaseURLTagged("ob-url")
                    }
                }
            }
            .padding(.top, WinTok.Sp.m)

            // 注意：这里刻意不放「显示完整密钥」的眼睛按钮。
            // ui-flow §6 曾设计过它，但项目硬约束是「界面永不显示完整值，掩码是唯一形式」，
            // 两条要求直接冲突时以硬约束为准：剪贴板是完整值的唯一出口。
            Card("API Key") {
                VStack(alignment: .leading, spacing: Tok.Sp.s) {
                    HStack(spacing: Tok.Sp.s) {
                        Text(keyDisplay)
                            .font(Tok.F.mono)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: Tok.Sp.s)
                        CopyIconButton(model: model, tag: "ob-key", label: "复制 API Key") {
                            model.copyKeyTagged("ob-key")
                        }
                        IconButton(systemName: "arrow.triangle.2.circlepath",
                                   label: "重新生成 API Key") {
                            model.requestReset()
                        }
                    }
                    Text("Key 只保存在本机 \(apiKeyPath)，界面只显示掩码。重新生成会让旧 Key 立即失效。")
                        .font(Tok.F.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, Tok.Sp.s)

            exampleSection
                .padding(.top, Tok.Sp.s)

            if let error = model.finishError {
                InlineFailure(message: error)
                    .padding(.top, Tok.Sp.m)
            }
        }
    }

    private var keyDisplay: String {
        model.keyExists ? model.keyMask : "尚未生成 · 完成时自动创建"
    }

    private var exampleSection: some View {
        VStack(alignment: .leading, spacing: Tok.Sp.s) {
            Button(action: { model.showExample.toggle() }) {
                HStack(spacing: Tok.Sp.xs) {
                    Image(systemName: model.showExample ? "chevron.down" : "chevron.right")
                        .font(.system(size: Tok.Size.iconXS, weight: .semibold))
                    Text("客户端接入示例")
                        .font(Tok.F.caption)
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
                .font(Tok.F.mono)
                .textSelection(.enabled)
                .foregroundStyle(.secondary)
                .padding(Tok.Sp.m)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: Tok.R.control, style: .continuous)
                        .fill(Color.primary.opacity(Tok.Fill.track))
                )
            }
        }
    }

    // ---------------------------------------------------------- 底栏

    private var footer: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: Tok.Sp.m) {
                footerLeading
                Spacer(minLength: 0)
                footerTrailing
            }
            .padding(.horizontal, WinTok.Sp.l)
            .frame(height: 56)
        }
    }

    @ViewBuilder
    private var footerLeading: some View {
        switch model.onStage {
        case .empty:
            Text("扫描只读本机应用与配置目录，不联网、不上传。")
                .font(Tok.F.caption)
                .foregroundStyle(.tertiary)
        case .scanning:
            if model.scanFailed {
                TextLink(title: "手动添加", action: { model.useManualAdd() })
            } else {
                Text("随时可以取消，已找到的会保留。")
                    .font(Tok.F.caption)
                    .foregroundStyle(.tertiary)
            }
        case .results:
            TextLink(title: "返回", action: { model.beginOnboarding() })
        case .config:
            TextLink(title: "上一步", action: { model.backFromConfig() })
        }
    }

    @ViewBuilder
    private var footerTrailing: some View {
        switch model.onStage {
        case .empty:
            EmptyView()
        case .scanning:
            if model.scanFailed {
                PrimaryActionButton("重新扫描", large: true) { model.startScan() }
            } else {
                ActionButton("取消扫描") { model.cancelScan() }
            }
        case .results:
            HStack(spacing: Tok.Sp.s) {
                ActionButton("重新扫描", symbol: "arrow.clockwise") { model.startScan() }
                PrimaryActionButton("下一步", large: true, disabled: !model.canAdvance) {
                    model.advanceToConfig()
                }
                .keyboardShortcut(.defaultAction)
            }
        case .config:
            HStack(spacing: Tok.Sp.s) {
                if model.finishing {
                    ProgressView().controlSize(.small)
                }
                PrimaryActionButton(model.finishing ? "正在启动…" : "完成并启动", large: true,
                                    disabled: model.finishing) {
                    model.finishOnboarding()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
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
    /// 面板打开时装上的全局鼠标点击监控：点面板之外任何地方都收起，
    /// 不必再点一次菜单栏图标（NSPopover 的 .transient 在状态栏 app 里不可靠）。
    private var outsideClickMonitor: Any?
    /// 本地监控：点击落在本 app 的其它窗口（如主窗口）时也能收起面板。
    private var outsideClickLocalMonitor: Any?

    /// 第二个实例（双击 app / open -a）用来通知首个实例「把窗口打开」。
    static let showWindowNote = Notification.Name("com.hu.pier.show-window")

    func applicationDidFinishLaunching(_ notification: Notification) {
        migrateLegacyConfigIfNeeded()
        // 单实例：boot 由 launchd 起一份常驻进程；用户双击 app 时若已有实例在跑，
        // 就只发一条跨进程通知请它开窗，然后自身退出，不再出现第二个菜单栏图标。
        let myPid = ProcessInfo.processInfo.processIdentifier
        let snapshotMode = ProcessInfo.processInfo.environment["PIER_SNAPSHOT"] != nil
            || ProcessInfo.processInfo.environment["PIER_WINDOW_SNAPSHOT"] != nil
            || ProcessInfo.processInfo.environment["PIER_SELFTEST_STATUS"] == "1"
            || ProcessInfo.processInfo.environment["PIER_STATUS_PREVIEW"] != nil
            || ProcessInfo.processInfo.environment["PIER_PANEL_SELFTEST"] == "1"
        let sameBundle = NSRunningApplication.runningApplications(withBundleIdentifier: "com.hu.pier.menubar")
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
            button.image = Self.statusImage(model.iconHealth)
            button.imageScaling = .scaleNone
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(togglePanel)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "Pier"
        }
        updateStatusIcon(model.iconHealth)

        model.onHealthChange = { [weak self] health in
            self?.updateStatusIcon(health)
        }
        model.onModeChange = { [weak self] in
            self?.applyWindowMode()
        }
        model.onDockPreferenceChange = { [weak self] show in
            self?.applyDockVisibility(show)
        }
        applyDockVisibility(model.showInDock)
        buildMainMenu()

        panel = NSHostingController(rootView: PanelView(model: model))
        popover.contentViewController = panel
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentSize = NSSize(width: 320, height: 450)

        model.refresh(refreshStats: false)

        // 开发辅助：PIER_DEMO 存在时灌入可控数据，便于离屏核对有数据/失败态的排版。
        if let demo = ProcessInfo.processInfo.environment["PIER_DEMO"] {
            model.seedDemoStats(failing: demo == "failed")
        }

        // 开发辅助：PIER_STATUS_PREVIEW=<png> 把四态菜单栏图标并排渲染成一张图后退出，
        // 用来核对「四种状态在真实菜单栏尺寸下是否可辨」——另外三态在真机上很难复现。
        if let path = ProcessInfo.processInfo.environment["PIER_STATUS_PREVIEW"] {
            writeStatusPreview(to: path)
            return
        }

        // 开发辅助：PIER_APPEARANCE=dark|light 强制外观，用来在离屏快照里
        // 分别核对深浅两种模式（深色是最容易被漏掉的一侧）。
        if let appearance = ProcessInfo.processInfo.environment["PIER_APPEARANCE"] {
            NSApp.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        }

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

        // 开发辅助：以 PIER_OPEN_PANEL=1 启动时自动展开面板，便于截图核对。
        if ProcessInfo.processInfo.environment["PIER_OPEN_PANEL"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.showPanel()
            }
        }

        // 回归自测：PIER_PANEL_SELFTEST=1 验证「点面板外收起、点面板内不收起」。
        if ProcessInfo.processInfo.environment["PIER_PANEL_SELFTEST"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self else { NSApp.terminate(nil); return }
                self.showPanel()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    let shown = self.popover.isShown
                    let panelFrame = self.popover.contentViewController?.view.window?.frame ?? .zero
                    let inside = NSPoint(x: panelFrame.midX, y: panelFrame.midY)
                    let outside = NSPoint(x: 20, y: 20)
                    self.dismissPanelIfOutside(at: inside)
                    let afterInside = self.popover.isShown
                    self.dismissPanelIfOutside(at: outside)
                    // performClose 带关闭动画，等它跑完再读 isShown
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        let afterOutside = self.popover.isShown
                        print("SELFTEST_PANEL shown=\(shown) insideStays=\(afterInside) outsideCloses=\(!afterOutside)")
                        fflush(stdout)
                        NSApp.terminate(nil)
                    }
                }
            }
            return
        }

        // 开发辅助：PIER_OPEN_WINDOW=1 启动时直接打开主窗口。
        if ProcessInfo.processInfo.environment["PIER_OPEN_WINDOW"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.showMainWindow()
            }
        }

        // 回归自测：PIER_SELFTEST_STATUS=1 打印状态项的真实状态（是否可见、按钮与
        // 所在窗口几何、图标像素尺寸与平均色），用来在不依赖录屏权限的情况下核对
        // 「菜单栏图标到底有没有、是不是真的画出了有色圆点」。
        if ProcessInfo.processInfo.environment["PIER_SELFTEST_STATUS"] == "1" {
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
                    + "isTemplate=\(button?.image?.isTemplate.description ?? "nil") "
                    + "breathing=\(self.iconBreathActive)")
                // 把状态项所在窗口自身的绘制内容存成 PNG，核对圆点确实被画出来。
                if let path = ProcessInfo.processInfo.environment["PIER_SELFTEST_STATUS_PNG"],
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

        // 开发辅助：PIER_WINDOW_SNAPSHOT=<png 路径> 时把主窗口渲染成 PNG 后退出，
        // 用于不依赖录屏权限的视觉核对。PIER_WINDOW_PAGE 可指定要截哪一页。
        if let path = ProcessInfo.processInfo.environment["PIER_WINDOW_SNAPSHOT"] {
            if let name = ProcessInfo.processInfo.environment["PIER_WINDOW_PAGE"] {
                if let page = Page(rawValue: name) {
                    model.page = page
                } else if let stage = OnboardStage(rawValue: name) {
                    prepareOnboardSnapshot(stage)
                }
            }
            // 开发辅助：PIER_AGENT_DETAIL=<id> 直接展开某个智能体的配置页，
            // 用来离屏核对详情页排版（列表页与详情页是同一 route 的两种状态）。
            if let detailID = ProcessInfo.processInfo.environment["PIER_AGENT_DETAIL"] {
                model.page = .agents
                model.showAgentDetail(detailID)
            }
            // 开发辅助：PIER_REQUEST_EXPAND=<序号> 时展开请求页第 N 条详情，
            // 用来离屏核对「点开单条记录看请求/返回」的排版（0 = 第一条）。
            if let idxText = ProcessInfo.processInfo.environment["PIER_REQUEST_EXPAND"],
               let idx = Int(idxText) {
                model.page = .requests
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                    guard let self else { return }
                    let recents = self.model.allRecentEntries()
                    if idx >= 0, idx < recents.count {
                        self.model.expandedRequestID = recents[idx].id
                    }
                }
            }
            // 开发辅助：PIER_AGENT_SCAN=1 时把智能体页固定在扫描中状态，
            // 用来离屏核对新的「扫描状态页」排版。
            if ProcessInfo.processInfo.environment["PIER_AGENT_SCAN"] == "1" {
                model.page = .agents
                model.agentScanning = true
                model.agentScanned = false
                model.agentFindings = AgentCatalog.probes.compactMap { $0.detect() }
                model.agentScanCaption = "正在检查 DeepSeek Harness…"
                model.agentScanProgress = 0.6
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.buildMainWindow()
                if let dimensions = ProcessInfo.processInfo.environment["PIER_WINDOW_SIZE"] {
                    let size = dimensions.split(separator: "x").compactMap { Int($0) }
                    if size.count == 2, size[0] >= 720, size[1] >= 520 {
                        self?.mainWindow?.setContentSize(NSSize(width: size[0], height: size[1]))
                    }
                }
                self?.mainWindow?.orderFrontRegardless()
                // 快照要反映「真实运行时」的样子：统计是懒加载的，这里补一次带
                // stats 的刷新，否则请求页的数字列永远显示「—」。
                self?.model.refresh(refreshStats: true)
                // 回归自测：PIER_SELFTEST_RESIZE=1 时先把窗口拉大，再触发一次刷新，
                // 然后打印刷新前后的窗口尺寸。用来验证「缩放后自己弹回」不再复现。
                if ProcessInfo.processInfo.environment["PIER_SELFTEST_RESIZE"] == "1" {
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
                // 真实模型目录读取时间取决于外部客户端，快照检查允许等待读取完成。
                let delay = Double(ProcessInfo.processInfo.environment["PIER_WINDOW_SNAPSHOT_DELAY"] ?? "") ?? 2.2
                DispatchQueue.main.asyncAfter(deadline: .now() + min(30, max(0, delay))) {
                    self?.writeWindowSnapshot(to: path)
                    NSApp.terminate(nil)
                }
            }
        }

        // 开发辅助：PIER_SNAPSHOT=<png 路径> 时把面板自身渲染成 PNG 后退出。
        if let path = ProcessInfo.processInfo.environment["PIER_SNAPSHOT"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.showPanel()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                    self?.writeSnapshot(to: path)
                    NSApp.terminate(nil)
                }
            }
        }
    }

    // ---------------------------------------------------------- 状态图标（呼吸）

    /// 运行中的呼吸动效：不改变图标形状，只让它在 0.42–1.0 亮度之间缓慢起伏。
    /// 停止运行时停掉定时器并恢复不透明，避免「关掉服务后图标还在闪」。
    private var iconBreathTimer: Timer?
    private var iconBreathPhase: Double = 0
    private var iconBreathActive = false

    /// 应用一个健康状态到菜单栏图标：换图 + 按是否运行决定呼吸开关。
    private func updateStatusIcon(_ health: Health) {
        guard let button = statusItem.button else { return }
        button.image = Self.statusImage(health)
        button.toolTip = "Pier · \(HealthState.resolve(health).text)"
        // 只要在跑就呼吸（凭据将到期/异常是在运行之上的提醒，不该让图标停住）
        if health.reachable { startBreathing() } else { stopBreathing() }
    }

    private func startBreathing() {
        guard !iconBreathActive else { return }
        iconBreathActive = true
        iconBreathPhase = 0
        // 0.06s ≈ 16fps，正弦周期约 2.4s；纯 alpha 变化对模板图标同样生效。
        let timer = Timer(timeInterval: 0.06, repeats: true) { [weak self] _ in
            guard let self, let button = self.statusItem.button else { return }
            self.iconBreathPhase += 0.06 * 2 * Double.pi / 2.4
            let wave = 0.5 + 0.5 * cos(self.iconBreathPhase)   // 1 → 0 → 1
            button.alphaValue = 0.42 + 0.58 * wave
        }
        // common modes：菜单展开 / 拖拽时呼吸也不冻结
        RunLoop.main.add(timer, forMode: .common)
        iconBreathTimer = timer
    }

    private func stopBreathing() {
        iconBreathTimer?.invalidate()
        iconBreathTimer = nil
        iconBreathActive = false
        statusItem?.button?.alphaValue = 1.0
    }

    /// 把四种状态图标并排画成一张 PNG（48pt 高，每个图标间隔 16pt）。
    private func writeStatusPreview(to path: String) {
        let states: [Health] = [
            Health(reachable: true, ok: true, source: "x", expiresAtMs: 0),
            Health(reachable: true, ok: true, source: "x",
                   expiresAtMs: Date().timeIntervalSince1970 * 1000 + 86_400_000),
            Health(reachable: true, ok: false, source: "x", expiresAtMs: 0),
            Health(reachable: false, ok: false, source: "x", expiresAtMs: 0)
        ]
        let cell: CGFloat = 40
        let canvas = NSImage(size: NSSize(width: cell * CGFloat(states.count), height: 40))
        canvas.lockFocus()
        NSColor.controlBackgroundColor.setFill()
        NSRect(origin: .zero, size: canvas.size).fill()
        for (i, health) in states.enumerated() {
            let image = Self.statusImage(health)
            let rect = NSRect(x: CGFloat(i) * cell + 12, y: 12, width: 16, height: 16)
            image.draw(in: rect, from: .zero, operation: .sourceOver,
                       fraction: 1.0, respectFlipped: false, hints: nil)
        }
        canvas.unlockFocus()
        if let tiff = canvas.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
            print("STATUS_PREVIEW \(path)")
            fflush(stdout)
        }
        NSApp.terminate(nil)
    }

    private func writeSnapshot(to path: String) {
        guard let view = panel?.view else { return }
        // showPanel() 会先真实刷新一次，把演示数据盖掉；快照前再灌一次，
        // 保证 PIER_DEMO 下看到的是「有请求记录」的排版。仅开发辅助路径。
        if let demo = ProcessInfo.processInfo.environment["PIER_DEMO"] {
            model.seedDemoStats(failing: demo == "failed")
        }
        // 快照要跟随当前外观（PIER_APPEARANCE），否则弹层永远按浅色渲染
        if let appearance = NSApp.appearance { view.appearance = appearance }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
    }

    private func writeWindowSnapshot(to path: String) {
        guard let window = mainWindow, let view = window.contentView else { return }
        if let demo = ProcessInfo.processInfo.environment["PIER_DEMO"] {
            model.seedDemoStats(failing: demo == "failed")
        }
        // seedDemoStats 会把 agentScanning 复位；快照模式下的扫描态要在播种之后重新应用
        if ProcessInfo.processInfo.environment["PIER_AGENT_SCAN"] == "1" {
            model.agentScanning = true
            model.agentScanned = false
            model.agentFindings = AgentCatalog.probes.compactMap { $0.detect() }
            model.agentScanCaption = "正在检查 DeepSeek Harness…"
            model.agentScanProgress = 0.6
        }
        if let appearance = NSApp.appearance { view.appearance = appearance }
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
            // PIER_FINDINGS=1 时带上真实探测结果，用于核对列表态；默认保持空态。
            if ProcessInfo.processInfo.environment["PIER_FINDINGS"] == "1" {
                var found = model.findings
                for id in ["teleagent", "workbuddy", "deepseek-harness", "claude-code", "cursor"] {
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

    /// 主窗口只创建一次；关闭后下次点「打开 Pier」重新构建，保持内存干净。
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
            // 引导态是完全固定的 560×520，不需要让 hosting controller 参与定尺寸：
            // 参与后会按「内容 + 标题栏」反推 552pt，底部多出一条空白。
            controller.sizingOptions = model.onboarding ? [] : [.minSize]
        }
        let window = NSWindow(contentViewController: controller)
        window.title = "Pier"
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        if !model.onboarding { window.styleMask.insert(.resizable) }
        window.titlebarAppearsTransparent = false
        window.titleVisibility = .visible
        window.isReleasedWhenClosed = false
        if model.onboarding {
            // frame 尺寸即 560×520（.fullSizeContentView 下内容铺满整窗），
            // 因此这里只约束宽度，高度交给 pinOnboardFrame。
            window.contentMinSize = NSSize(width: onboardSize.width, height: 0)
        } else {
            window.contentMinSize = NSSize(width: 720, height: 520)
        }
        // 自动记忆的尺寸名必须放在手动设尺寸之前：先让它恢复上次的窗口框，
        // 只有恢复不到时才用默认尺寸 + 居中。原来的顺序是先 center 再挂
        // autosave 名，导致每次重建窗口都会把用户的尺寸盖掉。
        let autosaveName = model.onboarding ? "PierOnboardWindow" : "PierMainWindow"
        let snapshot = ProcessInfo.processInfo.environment["PIER_WINDOW_SNAPSHOT"] != nil
        if !snapshot { window.setFrameAutosaveName(autosaveName) }
        let restored = !snapshot && window.setFrameUsingName(autosaveName)
        if model.onboarding {
            // 窗口是 .fullSizeContentView，contentView 直接铺满整个窗口框，
            // 所以「引导态 560×520」必须落在 frame 上而不是 contentSize 上
            // （用 contentSize 会多出 32pt 标题栏高度，底部留一条空白）。
            pinOnboardFrame(window, keepingOrigin: restored)
        } else if !restored {
            window.setContentSize(NSSize(width: 820, height: 580))
            window.center()
        }
        window.delegate = self
        mainWindow = window
    }

    /// 切换「是否在 Dock 显示」。
    ///
    /// `.regular` = 普通 app：Dock 里有图标、⌘Tab 能切到、菜单栏出现应用菜单；
    /// `.accessory` = 纯菜单栏 app：Dock 里没有，只剩顶部状态项。
    /// 默认 regular —— 用户装了一个软件，就该能在 Dock 里找到它。
    private func applyDockVisibility(_ visible: Bool) {
        NSApp.setActivationPolicy(visible ? .regular : .accessory)
    }

    /// 最小可用的主菜单：作为普通 app 运行时，⌘Q / ⌘W / ⌘H 需要有对应菜单项。
    private func buildMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 Pier",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        let openItem = NSMenuItem(title: "打开 Pier", action: #selector(showMainWindow), keyEquivalent: "o")
        openItem.target = self
        appMenu.addItem(openItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 Pier", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let quitItem = NSMenuItem(title: "退出 Pier", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        appMenu.addItem(quitItem)
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // NSSecureTextField 由窗口的 field editor 处理粘贴，保留系统快捷键和焦点。
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    /// 把引导态窗口钉成固定 560×520。保持已有位置，没有位置就居中。
    private func pinOnboardFrame(_ window: NSWindow, keepingOrigin: Bool) {
        var frame = window.frame
        frame.size = onboardSize
        if keepingOrigin {
            window.setFrame(frame, display: false)
        } else {
            window.setFrame(frame, display: false)
            window.center()
        }
    }

    /// 刷新期间的几何守护：只还原「非用户操作」造成的窗口尺寸/位置变化。
    /// 用户正在拖拽（inLiveResize）时完全不动，避免打断缩放。
    private func restorePinnedFrame(_ pinned: NSRect?) {
        guard let window = mainWindow, !window.inLiveResize,
              let pinned, window.frame != pinned else { return }
        window.setFrame(pinned, display: false)
    }

    /// 引导 ⇆ 就绪切换时调整窗口：引导态固定 560×520 不可缩放，就绪态恢复自由尺寸。
    /// 幂等保护：模式没变就完全不动窗口，避免重复触发时覆盖用户当前尺寸。
    private func applyWindowMode() {
        guard let window = mainWindow else { return }
        let onboarding = model.onboarding
        if lastAppliedWindowMode == onboarding { return }
        lastAppliedWindowMode = onboarding
        if onboarding {
            window.styleMask.remove(.resizable)
            window.contentMinSize = NSSize(width: onboardSize.width, height: 0)
            pinOnboardFrame(window, keepingOrigin: true)
        } else {
            window.contentMinSize = NSSize(width: 720, height: 520)
            window.styleMask.insert(.resizable)
            let autosaveName = "PierMainWindow"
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
            if popover.isShown { closePanel() }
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
        installOutsideClickMonitor()
    }

    private func closePanel() {
        removeOutsideClickMonitor()
        popover.performClose(nil)
        statusItem.button?.highlight(false)
    }

    /// 面板打开后监听全局鼠标按下：只要落点不在面板窗口内（也不在状态栏按钮上），
    /// 就收起面板。用全局监控（global）而不是本地，才能收到别的 app 里的点击。
    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            DispatchQueue.main.async { self?.dismissPanelIfOutside() }
        }
        outsideClickLocalMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            self?.dismissPanelIfOutside()
            return event
        }
    }

    private func removeOutsideClickMonitor() {
        if let m = outsideClickMonitor {
            NSEvent.removeMonitor(m)
            outsideClickMonitor = nil
        }
        if let m = outsideClickLocalMonitor {
            NSEvent.removeMonitor(m)
            outsideClickLocalMonitor = nil
        }
    }

    private func dismissPanelIfOutside(at mouseOverride: NSPoint? = nil) {
        guard popover.isShown else { return }
        let mouse = mouseOverride ?? NSEvent.mouseLocation
        // 面板自己的窗口区域：点在面板里不关
        if let win = popover.contentViewController?.view.window, win.frame.contains(mouse) {
            return
        }
        // 状态栏按钮区域：由 togglePanel 自己处理（避免「点图标想关却被这里关了又开」）
        if let btn = statusItem.button, let btnWindow = btn.window {
            let inWindow = btn.convert(btn.bounds, to: nil)
            let inScreen = btnWindow.convertToScreen(inWindow)
            if inScreen.contains(mouse) { return }
        }
        closePanel()
    }

    private func showContextMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "打开 Pier", action: #selector(showMainWindow), keyEquivalent: "").target = self
        menu.addItem(withTitle: "显示菜单栏面板", action: #selector(showPanel), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "复制 Base URL", action: #selector(copyBaseURL), keyEquivalent: "").target = self
        menu.addItem(withTitle: "退出 Pier", action: #selector(quit), keyEquivalent: "q").target = self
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
        removeOutsideClickMonitor()
        statusItem.button?.highlight(false)
    }

    // ---------------------------------------------------------- 菜单栏图标

    /// 菜单栏图标 = 品牌标记（三块叠石）+ 状态角标。
    ///
    /// 应用标识必须恒定可见（上一版用状态符号替换标识，正常态只剩一个白点，
    /// 看起来像「没有图标」），所以石头堆始终在，状态只做叠加：
    ///
    /// | 状态 | 角标 |
    /// | --- | --- |
    /// | 正常 | 无 |
    /// | 凭据将到期 | 右下角小圆点 |
    /// | 凭据异常 | 右上角感叹号 |
    /// | 服务未运行 | 整块石头打斜杠 |
    ///
    /// 用 `isTemplate = true` 交给系统着色，永远是单色。
    static func statusImage(_ health: Health) -> NSImage {
        let state = HealthState.resolve(health)
        let size = NSSize(width: 20, height: 18)

        let image = NSImage(size: size, flipped: false) { rect in
            drawMark(in: rect)
            drawEndpoint(state, in: rect)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Pier · \(state.text)"
        return image
    }

    /// 菜单栏图形：与 App 图标同构的「圆弧 + 端点」，按 16px 专用稿的比例加粗（描边 ≈ 16% 边长），
    /// 保证在菜单栏那么小的尺寸下不糊。逻辑坐标 18×18，y 向上。
    ///
    /// 四态不用另加角标，而是**让端点自己变形**——它就是状态灯：
    ///   正常 = 实心点 / 将到期 = 空心圈 / 凭据异常 = 惊叹号 / 服务未运行 = 整体打斜杠
    private static let markSize: CGFloat = 18
    private static let arcCenter = CGPoint(x: 7.85, y: 9.00)
    private static let arcRadius: CGFloat = 5.01
    private static let arcWidth: CGFloat = 3.70
    private static let dotCenter = CGPoint(x: 13.55, y: 9.00)
    private static let dotSize: CGFloat = 3.15

    private static func drawMark(in rect: NSRect) {
        let scale = rect.width / markSize
        NSColor.black.setStroke()
        let arc = NSBezierPath()
        // 从 +30° 逆时针绕到 -30°（=330°），走 300°，开口留在右侧
        arc.appendArc(withCenter: CGPoint(x: arcCenter.x * scale, y: arcCenter.y * scale),
                      radius: arcRadius * scale,
                      startAngle: 30, endAngle: -30, clockwise: false)
        arc.lineWidth = arcWidth * scale
        arc.lineCapStyle = .butt
        arc.stroke()
    }

    /// 端点：按状态变形
    private static func drawEndpoint(_ state: HealthState, in rect: NSRect) {
        let scale = rect.width / markSize
        let c = CGPoint(x: dotCenter.x * scale, y: dotCenter.y * scale)
        let d = dotSize * scale
        NSColor.black.setFill()

        switch state {
        case .healthy:
            NSBezierPath(ovalIn: CGRect(x: c.x - d/2, y: c.y - d/2, width: d, height: d)).fill()

        case .unverified, .expiringSoon:
            // 空心圈：还是「在这里」，但提醒你留意
            let ring = NSBezierPath(ovalIn: CGRect(x: c.x - d/2, y: c.y - d/2, width: d, height: d))
            ring.lineWidth = 1.1 * scale
            NSColor.black.setStroke()
            ring.stroke()

        case .verificationFailed, .credentialBroken:
            // 三角形：在 18px 下，三角形轮廓和圆点/圆环的剪影差别最大，最好认
            let h = d * 1.75
            let w = d * 1.9
            let tri = NSBezierPath()
            tri.move(to: CGPoint(x: c.x, y: c.y + h * 0.55))
            tri.line(to: CGPoint(x: c.x + w/2, y: c.y - h * 0.45))
            tri.line(to: CGPoint(x: c.x - w/2, y: c.y - h * 0.45))
            tri.close()
            tri.lineJoinStyle = .round
            tri.fill()

        case .down:
            // 端点保留，但整枚图标被划掉
            NSBezierPath(ovalIn: CGRect(x: c.x - d/2, y: c.y - d/2, width: d, height: d)).fill()
            let slash = NSBezierPath()
            slash.move(to: CGPoint(x: 2.0 * scale, y: 1.6 * scale))
            slash.line(to: CGPoint(x: 16.2 * scale, y: 16.4 * scale))
            slash.lineWidth = 1.9 * scale
            slash.lineCapStyle = .round
            NSColor.black.setStroke()
            slash.stroke()
        }
    }
}

// MARK: - 文件读取

func readAPIKey() -> String? {
    guard let text = try? String(contentsOfFile: apiKeyPath, encoding: .utf8) else { return nil }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

/// 本机 API Key 的合法性粗校验（与 BridgeModel.isValidAPIKey 同一口径）。
/// 放在文件层，任何调用方（复制、重启、探测）都不会把脏内容当成密钥用。
func isPlausibleAPIKey(_ key: String) -> Bool {
    if key.isEmpty || key.count < 16 || key.count > 128 { return false }
    if key.contains("\n") || key.contains(" ") || key.contains("\t") { return false }
    for ch in ["{", "}", "\"", ":"] where key.contains(ch) { return false }
    return true
}

// MARK: - 入口

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
// 默认作为普通 app 启动（Dock 可见）；偏好为「只在菜单栏」时，
// AppDelegate 会在启动后立刻切到 .accessory。这里先给一个安全默认值。
app.setActivationPolicy(.regular)
app.run()
