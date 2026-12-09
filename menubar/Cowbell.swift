// Cowbell 菜单栏小程序
// 单文件 AppKit，无 storyboard；由 bin/build-menubar.sh 编译成 .app。
// 全部路径按约定探测，跨机器可用：
//   bridge      http://127.0.0.1:8642  （--port 改了的话用 COWBELL_URL 覆盖）
//   配置目录     ~/.config/cowbell/{api-key,...}
//   launchd     gui/<uid>/com.hu.cowbell
//   日志        /tmp/cowbell.{out,err}.log

import AppKit

// MARK: - 常量

let bridgeURL = ProcessInfo.processInfo.environment["COWBELL_URL"]
    ?? "http://127.0.0.1:8642"
let confDir = NSHomeDirectory() + "/.config/cowbell"
let apiKeyPath = confDir + "/api-key"
let label = "com.hu.cowbell"
let logPaths = [
    FileManager.default.temporaryDirectory.appendingPathComponent("cowbell.out.log"),
    FileManager.default.temporaryDirectory.appendingPathComponent("cowbell.err.log"),
]

// MARK: - 状态模型

struct Health {
    var ok = false              // 服务可达且 credential.ok
    var reachable = false
    var source = ""
    var expiresAtMs: Double?

    var expiresInDays: Double? {
        guard let ms = expiresAtMs else { return nil }
        return (ms / 1000 - Date().timeIntervalSince1970) / 86400
    }
}

// MARK: - 菜单栏应用

final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var menu: NSMenu!
    var health = Health()
    var timer: Timer?

    // 动态菜单项（状态区块）
    let line1 = NSMenuItem(title: "检查中…", action: nil, keyEquivalent: "")
    let line2 = NSMenuItem(title: " ", action: nil, keyEquivalent: "")
    let line3 = NSMenuItem(title: " ", action: nil, keyEquivalent: "")

    func applicationDidFinishLaunching(_ n: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = Self.dotImage(color: .systemGray)

        menu = NSMenu()
        menu.autoenablesItems = false

        for item in [line1, line2, line3] {
            item.isEnabled = false
            menu.addItem(item)
        }

        menu.addItem(.separator())

        addItem("复制 Base URL", #selector(copyBaseURL))
        addItem("复制 API Key", #selector(copyAPIKey))
        addItem("复制完整接入配置", #selector(copyFullConfig))

        menu.addItem(.separator())
        addItem("打开日志", #selector(openLogs))
        addItem("打开配置目录", #selector(openConfDir))
        addItem("重启服务", #selector(restartService))

        menu.addItem(.separator())
        addItem("退出", #selector(quit))

        statusItem.menu = menu
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    private func addItem(_ title: String, _ action: Selector) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
    }

    // MARK: 状态轮询

    @objc func refresh() {
        let url = URL(string: bridgeURL + "/healthz")!
        let req = URLRequest(url: url, timeoutInterval: 3)

        let task = URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
            var h = Health()
            if let http = resp as? HTTPURLResponse, http.statusCode == 200, let data {
                h.reachable = true
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let cred = obj["credential"] as? [String: Any] {
                        h.source = (cred["source"] as? String) ?? ""
                        if let exp = cred["expires_at"] as? Double { h.expiresAtMs = exp }
                        h.ok = (cred["ok"] as? Bool) ?? false
                    }
                    if (obj["status"] as? String) == "ok" { h.ok = h.ok }
                    else { h.ok = false }
                }
                if h.source.isEmpty { h.ok = false; h.source = "未知" }
            }
            DispatchQueue.main.async { self?.apply(h) }
        }
        task.resume()
    }

    private func apply(_ h: Health) {
        health = h
        // 指示灯：绿=凭据正常；橙=服务活着但凭据有问题/快过期；红=不可达
        let color: NSColor
        if !h.reachable { color = .systemRed }
        else if !h.ok { color = .systemOrange }
        else if let d = h.expiresInDays, d < 3 { color = .systemYellow }
        else { color = .systemGreen }
        statusItem.button?.image = Self.dotImage(color: color)

        line1.title = h.reachable ? "服务运行中（端口 \(URL(string: bridgeURL)?.port ?? 8642)）" : "服务未响应"
        line2.title = "凭据来源：\(h.source.isEmpty ? "—" : h.source)"
        if let d = h.expiresInDays {
            line3.title = String(format: "凭据剩余：%.1f 天（约 %@ 到期）", d, Self.dateText(ms: health.expiresAtMs!))
        } else {
            line3.title = "凭据剩余：—"
        }
    }

    private static func dateText(ms: Double) -> String {
        let f = DateFormatter()
        f.dateFormat = "M月d日 HH:mm"
        return f.string(from: Date(timeIntervalSince1970: ms / 1000))
    }

    static func dotImage(color: NSColor) -> NSImage {
        let size = NSSize(width: 12, height: 12)
        let img = NSImage(size: size)
        img.lockFocus()
        color.setFill()
        let rect = NSRect(x: 2.5, y: 2.5, width: 7, height: 7)
        NSBezierPath(ovalIn: rect).fill()
        img.unlockFocus()
        return img
    }

    // MARK: 动作

    private func put(_ s: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
    }

    private func readAPIKey() -> String? {
        let s = (try? String(contentsOfFile: apiKeyPath, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (s?.isEmpty == false) ? s : nil
    }

    @objc func copyBaseURL() { put(bridgeURL + "/v1") }

    @objc func copyAPIKey() {
        if let k = readAPIKey() { put(k) }
        else { speakError("未找到 \(apiKeyPath)") }
    }

    @objc func copyFullConfig() {
        var s = """
        Base URL: \(bridgeURL)/v1
        Model:    chat-pro / chat-lite / chat-nano
        """
        if let k = readAPIKey() { s += "\nAPI Key:  \(k)" }
        put(s)
    }

    @objc func openLogs() {
        for url in logPaths { NSWorkspace.shared.open(url) }
    }

    @objc func openConfDir() {
        NSWorkspace.shared.open(URL(fileURLWithPath: confDir))
    }

    @objc func restartService() {
        let uid = getuid()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["kickstart", "-k", "gui/\(uid)/\(label)"]
        try? p.run()
        // kickstart 走异步，稍等一下再刷新
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.refresh()
        }
    }

    @objc func quit() { NSApp.terminate(nil) }

    private func speakError(_ msg: String) {
        let a = NSAlert()
        a.messageText = msg
        a.runModal()
    }
}

// MARK: - 启动

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // 不出现在 Dock
app.run()
