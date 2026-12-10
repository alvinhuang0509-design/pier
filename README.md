# Cowbell

**Cowbell** 把 **TeleAgent（中国电信 星辰超级智能体）** 的模型能力暴露为**本地 OpenAI 兼容 API**，
让任意客户端（Cursor、Cherry Studio、Continue、脚本、其他 Agent）共享同一份已登录账号。

- 复用 `dsh-connect-teleagent` v1.2.6 的 **v1 双轮 HMAC-SHA256 签名**（已对真实网关验证）
- 凭据优先读 TeleAgent.app 的 `token.json`，回退到 `~/.dsh/.credentials.yaml`（与 DSH 插件同一份存储）
- 零第三方依赖（仅 Node.js 内置模块），也不需要 DSH 正在运行
- 内置**串行 + 最小间隔**限流，保护账号不被风控
- 一条命令装成 **launchd 常驻服务 + 菜单栏小图标**（崩溃自愈、开机自启；仓库自带预编译 app，换机器无需编译）
- 附带**可打开的窗口应用**（侧边栏五页：概览 / 凭据 / 模型 / 请求 / 设置）和按 HIG 绘制、由代码生成的 App 图标
- **不用手填 token**：直接读 TeleAgent.app 自己的登录凭据，App 每天续期，bridge 每次请求重读

## 一条命令装好（新 mac）

前置只有两件事：**这台 Mac 上装了 TeleAgent.app 并且已经登录**，以及能联网拿到本仓库。

```bash
# 把「你的账号」换成你浏览器的仓库地址（例如 https://github.com/you/cowbell.git）
git clone https://github.com/你的账号/cowbell.git ~/cowbell && sh ~/cowbell/install.sh
```

装完就有：`http://127.0.0.1:8642/v1` 的 OpenAI 兼容接口、菜单栏小图标、开机自启、崩溃自愈。

- 仓库自带**预编译的通用菜单栏程序**，没装 Xcode 命令行工具也能用
- 没填过 token：脚本会提示你去导出一份主密钥文件（钥匙串里点「始终允许」），之后全自动
- 再次执行同一条命令就是**升级**（同步代码 + 重启服务），幂等
- 不想装菜单栏图标：`sh install.sh --no-menubar`

更多的分步说明见 [换一台 Mac 部署](#换一台-mac-部署)。

## 快速开始

在本机源码目录里开发时：

长期常驻（推荐，装完就有菜单栏图标和开机自启）：

```bash
cd cowbell
sh bin/install-daemon.sh
```

只想临时跑一下：

```bash
cd cowbell
node server.mjs                        # 默认 http://127.0.0.1:8642/v1
# 或带访问密钥（推荐给跨设备场景）：
node server.mjs --port 8642 --api-key 'my-secret'
```

验证：

```bash
curl http://127.0.0.1:8642/healthz
curl http://127.0.0.1:8642/v1/models
curl http://127.0.0.1:8642/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"chat-pro","messages":[{"role":"user","content":"你好"}]}'
```

## 端点

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| GET | `/healthz` | 存活与凭据状态（含 token 过期时间），无需鉴权 |
| GET | `/admin/stats` | 运行统计：请求数 / 错误数 / 队列 / 限流 / 最近 20 条请求（需 Bearer 密钥） |
| GET | `/v1/models` | `chat-nano`（轻量）/ `chat-lite`（智能）/ `chat-pro`（旗舰），100K 上下文 / 16K 输出 |
| POST | `/v1/chat/completions` | OpenAI 格式；支持 `stream:true`（SSE 透传）、`tools`、`max_tokens`、`temperature` |

参数：`--port`（默认 8642）、`--host`（默认 127.0.0.1）、`--api-key`、
`--default-model`（未知模型名映射到这里，默认 chat-pro）、`--min-interval-ms`（默认 1500）。

## 客户端配置

**任何 OpenAI 兼容客户端**填：

```
Base URL: http://127.0.0.1:8642/v1
API Key:  （设置了 --api-key 时填该值，否则随便填）
Model:    chat-pro / chat-lite / chat-nano
```

- **Cursor / Continue / Cherry Studio**：选 "OpenAI / 自定义 OpenAI 兼容" 提供商，按上面填。
- **Python openai SDK**：

```python
from openai import OpenAI
client = OpenAI(base_url="http://127.0.0.1:8642/v1", api_key="sk-anything")
r = client.chat.completions.create(
    model="chat-pro",
    messages=[{"role": "user", "content": "你好"}],
)
print(r.choices[0].message.content)
```

- **DSH 内另一个 provider**：DSH 本身用 `dsh-connect-teleagent` 插件即可，无需再走 bridge。

思考过程：上游把思考放在非标准字段 `delta.reasoning`，bridge 在非流式响应中映射为
`message.reasoning_content`；流式响应原样透传（含 `reasoning`）。`content` 只含正式回答。

## 凭据

解析顺序（第一个可用的胜出，每次请求都会重新解析）：

1. **TeleAgent 桌面端自己的凭据** — `~/.local/share/TeleAgent/users/<uid>/app-auth/token.json`。
   桌面端每天自动续期一次，bridge 只读该文件并用 safeStorage 主密钥解密；
   文件 mtime 变化即自动失效缓存，**不需要重启 bridge，也不需要手工贴 token**。
   这条链需要 `install_id`（v1 签名必需），放在环境变量 `TELEAGENT_INSTALL_ID` 或 YAML 里即可。
2. `~/.dsh/.credentials.yaml` 的 `refs`：`TELEAGENT_ACCOUNT_<HEX>` 完整记录
   （token + device_id + install_id），其次 `TELEAGENT_ACCESS_TOKEN`。
3. 环境变量：`TELEAGENT_TOKEN`、`TELEAGENT_DEVICE_ID`、`TELEAGENT_INSTALL_ID`。

`install_id` 必须稳定；随意更换设备身份会触发风控。**不要删除或轮换现有凭据。**

> 注：环境变量前缀沿用 `TELEAGENT_`，YAML 引用键仍是 `TELEAGENT_ACCOUNT_<HEX>` /
> `TELEAGENT_ACCESS_TOKEN` —— 它们描述的是 **TeleAgent 账号凭据本身**（外部约定），
> Cowbell 只是读取方。改成别的名字会与 TeleAgent.app、DSH 插件的既有配置断开。

### 主密钥：一次性导入，之后无人值守（关键）

桌面端的 `token.json` 是加密的，密钥存在**登录钥匙串**（service `TeleAgent Safe Storage`）。
钥匙串读取是**上下文相关**的：屏幕解锁、有 GUI 会话、且有人能点「始终允许」弹窗时才成功；
在 launchd 后台、锁屏或无 TTY 场景下 `security find-generic-password` 会挂起直到超时（默认 20s → 直接放弃）。

而这个主密钥是**静态的**——它不随 token 轮换。所以只需成功读一次并落盘：

```bash
# 在你自己的 Terminal 里执行一次，弹窗时点「始终允许」
node bin/import-safe-storage-key.mjs
# → 写入 ~/.config/cowbell/safe-storage.key（0600），不打印密钥内容
```

之后设置环境变量即可完全脱离钥匙串：

```bash
export TELEAGENT_SAFE_STORAGE_PASSWORD_FILE="$HOME/.config/cowbell/safe-storage.key"
```

相关环境变量：

| 变量 | 作用 |
| --- | --- |
| `TELEAGENT_SAFE_STORAGE_PASSWORD_FILE` | 一次性导入的 0600 主密钥文件（**推荐**） |
| `TELEAGENT_SAFE_STORAGE_PASSWORD` | 直接给主密钥值（仅调试，会留在环境里） |
| `TELEAGENT_DATA_DIR` | 覆盖桌面端数据根目录（默认 `~/.local/share/TeleAgent`） |
| `TELEAGENT_KEYCHAIN_SERVICE` | 覆盖钥匙串 service 名（默认 `TeleAgent Safe Storage`） |

如果 `/healthz` 的 `credential.source` 是 `app:token.json`，说明走的是「桌面端自动续期」这条最好的链。

> 安全提示：`~/.config/cowbell/safe-storage.key` 等价于该桌面端加密凭据的主密钥，
> 只放在本机、保持 0600，不要进版本库、不要同步到网盘。旧版 `super-agent-runtime.log`
> 里可能留有明文 token，建议删除。

如果 `/healthz` 报 `未找到 TeleAgent 凭据`，先在 DSH 中安装并登录插件
`dsh-connect-teleagent`（README 有手动抓 token 的步骤），或确认 TeleAgent.app 处于登录状态。

## 风控（必读）

网关风控是**账号级**的，签名错误或并发探测会触发 `40105`（疑似攻击），继续请求会升级为
`40109`（封号，通常 24 小时–7 天）。本服务已内置保护：

1. **串行**：同一时刻只允许一个推理请求在飞。
2. **最小间隔**：默认请求之间 ≥1.5 秒（`--min-interval-ms`）。
3. 出错时返回上游真实原因（40105/40109/40104/40103/402），40105/40109 会给出明确停止提示。

请**不要**：
- 去掉或绕过这层限流；不要多开 bridge 实例并发；
- 用脚本批量压测网关；
- 把 `--host` 暴露到公网而不设 `--api-key`。

## 一键安装：后台服务 + 菜单栏（Mac mini 常驻）

一条命令搞定安装 / 更新 / 卸载，**同时装后台服务和菜单栏小图标**：

```bash
sh bin/install-daemon.sh              # 预检 → 同步代码 → 装两个 LaunchAgent → 自检
sh bin/install-daemon.sh --status     # 看两个服务的 launchctl 状态 + healthz
sh bin/install-daemon.sh --remove     # 卸载两个启动项（保留配置与运行副本）
sh bin/install-daemon.sh --no-menubar # 只要后台 API，不装菜单栏
```

脚本会自动：检测 node 并记住路径（`~/.config/cowbell/node-path`，launchd 的 PATH 里通常没有 nvm/homebrew 的 node）、
首次生成随机 `api-key`、记录稳定 `install-id`、把主密钥交给 0600 文件、必要时提示导入主密钥。

装完应看到：

```
65579	0	com.hu.cowbell
65623	0	com.hu.cowbell-menubar
{"status":"ok",...,"credential":{"source":"app:token.json",...}}
```

**为什么要「装」而不是直接指到工作区**：macOS TCC 把 `~/Documents` 列为受保护目录，
launchd 后台进程读取工作区里的脚本会直接 `Operation not permitted`（退出码 126）。
所以 `install-daemon.sh` 会把代码 rsync 到 `~/Library/Application Support/cowbell`，
plist 指向那份运行副本；改完工作区代码后再跑一次脚本即可热更新。

安装后的布局：

| 路径 | 作用 |
| --- | --- |
| `~/Library/Application Support/cowbell/` | 运行副本（launchd 实际执行这份） |
| `~/Library/LaunchAgents/com.hu.cowbell.plist` | 后台服务启动项（`RunAtLoad` + `KeepAlive`） |
| `~/Library/LaunchAgents/com.hu.cowbell-menubar.plist` | 菜单栏程序启动项（登录自启） |
| `~/Applications/Cowbell.app` | 菜单栏小程序 + 窗口应用（通用二进制，无第三方依赖） |
| `~/.config/cowbell/safe-storage.key` | 0600，safeStorage 主密钥 |
| `~/.config/cowbell/api-key` | 0600，客户端访问密钥（随机生成） |
| `~/.config/cowbell/install-id` | 0600，本机稳定 install_id |
| `~/.config/cowbell/node-path` | 0600，launchd 用的 node 绝对路径 |
| `/tmp/cowbell.out.log` / `.err.log` | 日志 |

启动脚本 `bin/launch.sh` 把密钥从 0600 文件读出来再 exec node，**敏感值不写进 plist**。
crash 后 launchd 会在 `ThrottleInterval`（10s）后自动拉起 —— 已实测 `kill -9` 后新 pid 接管、
`/healthz` 仍是 `app:token.json`。

> `--host` 默认就是 `127.0.0.1`，只监听本机回环。**不要**改成 `0.0.0.0` 而不设 `--api-key`。

## 菜单栏面板

装完后屏幕右上角菜单栏会有一个小圆点，颜色就是健康状态：

| 颜色 | 含义 |
| --- | --- |
| 🟢 绿 | 服务正常，凭据可用 |
| 🟡 黄 | 凭据还有不到 3 天过期 |
| 🟠 橙 | 端口通但凭据有问题（token 解不开 / 未登录） |
| 🔴 红 | 服务没起来（端口不通） |

点一下展开面板（320×660，浅色简洁风，全部中文），从上到下五块：

![菜单栏面板](docs/panel.png)

| 区块 | 内容 |
| --- | --- |
| 服务 | 状态、Base URL（可复制）、端口、限流、队列、运行时长 |
| 凭据 | 来源（`app:token.json` / YAML / 环境变量）、到期时间与剩余天数（≤3 天转黄） |
| 模型 | `chat-pro` 旗舰（默认）/ `chat-lite` 智能 / `chat-nano` 轻量，100K 窗口 · 16K 输出 |
| 本机 API Key | 掩码显示 + 复制 / 重新生成 / 复制完整配置 |
| 最近请求 | 最近 4 条的时间、模型、状态码、耗时；有失败时补一行错误计数 |

底部一排：日志 / 配置 / 重启 / 退出。右键点图标是精简菜单（复制 Base URL、复制 API Key、日志、重启、退出）。

- 面板可见时每 15 秒刷新一次；`/admin/stats` 只在面板打开时拉取，关掉就只剩 `/healthz` 轻量探测。
- 密钥**只写剪贴板，界面不显示完整值**。
- **「重新生成」只作用于本机**：重写 `~/.config/cowbell/api-key`（0600）并 `launchctl kickstart` 重启服务，
  不触碰 TeleAgent 账号凭据、不向上游轮换任何东西；已填过旧密钥的客户端需要换成新密钥。
- 想看面板长什么样又不想占屏：`COWBELL_SNAPSHOT=/tmp/panel.png ./Cowbell.app/Contents/MacOS/Cowbell` 会离屏渲染一张 PNG 后退出。

不想用 GUI 就 `--no-menubar`，或者直接 `--remove` 后只留后台服务。

## 窗口应用（v1.2.0）

菜单栏面板只适合快速扫一眼；要细看凭据、模型和请求记录时，用**主窗口**：

- **打开方式**：在 Finder / 程序坞里双击 `Cowbell.app`，或菜单栏图标**右键**（Control + 左键）
  菜单里选「打开 Cowbell」。菜单栏图标**左键**仍然是面板。
- 单实例：app 常驻在菜单栏，再次双击只是请已运行的这份把窗口打开，不会多出第二个图标。
- 单独一个 `NSWindow`，标题栏显示 `Cowbell` 与当前 Base URL，可缩放 / 最小化 / 关闭，
  默认 820×580、最小 720×520，位置和尺寸记在 `CowbellMainWindow`，下次打开回到原处。
- 关掉窗口不退出程序（后台服务与菜单栏照常工作）；再点「打开 Cowbell」是新窗口。
- 窗口打开期间同样每 15 秒刷新一次；窗口和面板都没开时只做 `/healthz` 轻量探测。

![窗口应用：概览](docs/window.png)

左侧竖排 5 页，右侧是选中页的内容：

| 页 | 内容 |
| --- | --- |
| 概览 | 服务状态大标题 + 状态胶囊；Base URL / 凭据来源 / 凭据到期；请求计数（累计 / 失败 / 队列 / 限流）；运行时长 / 默认模型 / 端口；快捷操作（复制 Base URL、复制 API Key、重启服务） |
| 凭据 | 上游凭据的来源、到期与可用性；本机 API Key 的掩码、复制、重新生成、复制完整配置 |
| 模型 | 三个模型的定位与默认标记；能力（100K 上下文、16K 输出、SSE 流式、纯对话） |
| 请求 | 最近请求表（时间 / 模型 / 流式 / 状态 / 耗时），失败行标红；仅显示本次启动以来 |
| 设置 | 监听地址、配置文件位置、打开日志 / 打开配置目录 / 重启服务；版本与限流说明；退出 Cowbell |

请求页长这样：

![窗口应用：请求](docs/window-requests.png)

想离屏看某页长什么样（不占屏、不需要录屏权限）：

```bash
COWBELL_WINDOW_SNAPSHOT=/tmp/win.png COWBELL_WINDOW_PAGE=requests \
  ~/Applications/Cowbell.app/Contents/MacOS/Cowbell   # 渲染一张 PNG 后退出
```

`COWBELL_WINDOW_PAGE` 取 `overview` / `credential` / `models` / `requests` / `settings`。

## 首次引导（v1.3.0）

第一次双击 `Cowbell.app`（本机还没有 API Key 时），主窗口变成一个固定 560×560 的引导流程；
完成或退出引导后恢复成可缩放的主窗口。已装过 Key 的机器不受影响。

四步引导，底部固定 footer（日志 / 配置 / 重启 / 退出全程可用）：

| 步骤 | 内容 |
| --- | --- |
| 开始 | Cowbell 图标 + 两句话说明：扫描只读本机应用与配置目录的存在性，不联网、不读内容；「扫描本机智能体」或「手动添加」 |
| 扫描 | 进度轮换文案（Claude Code / Codex / Cursor / Windsurf / Gemini CLI / Goose / TeleAgent 等 8 种），逐个点亮发现的行；可随时取消，已找到的保留 |
| 选择 | 单击选中、双击前进；只有 TeleAgent 标「可接入」，其余灰化为「仅识别」；空态给出安装指引与 `questionmark.folder` 插画；扫描失败有橙色告警与重试 |
| 配置 | 面包屑（扫描 → 选择 → 配置）；只读 Base URL + 复制；API Key 掩码显示、eye 切换、`doc.on.doc → checkmark` 1.2s 复制反馈；「重新生成」带 NSAlert 二次确认；可折叠的 curl 示例（含 curl / Codex / Claude Code 三种标签）；点「完成并启动」前实测 `/healthz` |

- 安全边界：扫描**只做存在性检查**（`FileManager.fileExists`），不解析、不打印、不复用任何凭据文件；
  引导全程不发起 chat 请求。
- 快速核对某一页（同主窗口快照钩子）：

  ```bash
  COWBELL_OPEN_WINDOW=1 COWBELL_WINDOW_SNAPSHOT=/tmp/ob.png COWBELL_WINDOW_PAGE=config \
    ~/Applications/Cowbell.app/Contents/MacOS/Cowbell
  # COWBELL_WINDOW_PAGE 取 empty / scanning / results / config
  # 结果页想带真实扫描行：再加 COWBELL_FINDINGS=1
  ```

交互与视觉规格的完整定义在 <docs/ui-flow.md>。

## 应用图标

![Cowbell 图标](icon/AppIcon-1024.png)

按 macOS Big Sur 之后的 HIG 画：1024×1024 画布、内容区 824×824 上下左右留白、
连续曲率的 squircle（超椭圆 n=5）而不是普通圆角、单一主张色渐变 + 纯白字形，
不加描边、不烘焙投影（阴影和圆角裁切交给系统）。

- 字形是「牛铃」：提梁 + 钟身 + 加宽底沿 + 铃舌。
- 图标由 `bin/make-icon.swift` 用 Core Graphics 直接画，**不依赖任何设计软件**：

  ```bash
  swift bin/make-icon.swift icon/            # 生成 icon/AppIcon.icns + AppIcon-1024.png
  ```

- `bin/build-menubar.sh` 会把 `icon/AppIcon.icns` 拷进 `Contents/Resources/` 并写
  `CFBundleIconFile=AppIcon`，所以重新编译后 Finder / 程序坞 / 关于面板里显示的就是它。
- 菜单栏顶部仍是模板化的单色小圆点（健康状态用颜色表达），不用彩色图标，避免抢视线。

## 换一台 Mac 部署

每台机器各自独立登录、各自一套配置，互不共用凭据。**最省事的是两条命令**：

```bash
git clone https://github.com/你的账号/cowbell.git ~/cowbell
sh ~/cowbell/install.sh
```

脚本会自己检查环境并一步步提示，缺什么说什么。分步拆开是这样：

1. 新 Mac 上装 **TeleAgent.app** 并登录（这是凭据来源，不登录就没有 `token.json`）。
2. 装 Node.js。若 node 不在标准 PATH，可 `export TELEAGENT_NODE=/path/to/node`，
   或把路径写进 `~/.config/cowbell/node-path`。
3. 在该 Mac 的**终端里**跑一次（会弹一次钥匙串授权，点「始终允许」）：
   ```bash
   node bin/import-safe-storage-key.mjs
   ```
   脚本检测到缺这个密钥文件时也会提示你跑。
4. 执行安装：
   ```bash
   sh install.sh
   ```
   它会为新机器**新生成** `install-id`（不要从旧机器拷贝，设备身份重复会触发风控）
   和新的 `api-key`；菜单栏程序用仓库里预编译的那份，不需要本机编译。

不需要复制旧机器的 `safe-storage.key`（每台机器的钥匙串不同），也不需要手工填 token ——
每条请求都会重新读本机 `token.json` 并解密。

## 测试

```bash
node tests/smoke.test.mjs
```

## 与 `dsh-connect-teleagent` 的关系

| | 插件 `dsh-connect-teleagent` | Cowbell |
| --- | --- | --- |
| 服务对象 | 仅 DSH 内部 LLM provider | 任意 OpenAI 兼容客户端 |
| 传输 | DSH `LlmAdapter` 进程内 | HTTP `http://127.0.0.1:8642/v1` |
| 凭据 | `~/.dsh/.credentials.yaml` | 同一份（只读） |
| 签名 | `lib/sign.js`（v1） | 同文件原样复用 |

两者可同时存在；插件负责 DSH 内对话，Cowbell 负责对外共享，互不干扰。
