# Pier

**Pier** 为 TeleAgent、WorkBuddy 和 ChatGPT（通过 Codex）提供独立的本机 OpenAI 兼容接口。
菜单栏应用负责查看状态和管理服务，客户端通过各自的本机地址调用模型。

**已通过 Codex 登录 ChatGPT 时，在 ChatGPT 详情页点「启动」即可。** Pier 调用官方客户端，无需单独配置 OpenAI API Key。账号授权与额度取决于 [Codex 登录方式](https://developers.openai.com/codex/auth/)和当前工作区权限。

- 界面**纯黑白**：没有强调色、没有语义色；状态靠图标形状、字重与填充深浅表达
- 复用 `dsh-connect-teleagent` 的 **v1 双轮 HMAC-SHA256 签名**（已对真实网关验证）
- 凭据优先读 TeleAgent.app 的 `token.json`，回退到 `~/.dsh/.credentials.yaml`（与 DSH 插件同一份存储）
- 桥接服务使用 Node.js 内置模块，ChatGPT 账号模式另需官方 Codex 客户端
- 内置**串行 + 最小间隔**限流，保护账号不被风控
- 菜单栏五页窗口应用：智能体 / 凭据 / 模型 / 请求 / 设置（桥接服务仪表盘）
- **多智能体桥接**：TeleAgent（8642）、WorkBuddy（8643）与 ChatGPT（8644）各自独立桥接、可同时运行；DeepSeek Harness 已识别、适配中
- **按智能体独立启停**：每个智能体一个独立服务与端口，默认不启动；在详情页/设置页/面板单独启动或停止某一个，互不影响
- **TeleAgent**：直接读 TeleAgent.app 自己的登录凭据，App 每天续期，bridge 每次请求重读

---

## 安装

需要 macOS 13+ 和 Node.js 22.19+。ChatGPT 需要官方 Codex 客户端，详情页支持安装及登录。

### 方式一：下载安装包（推荐给普通用户）

到 [Releases](https://github.com/alvinhuang0509-design/pier/releases) 下载最新的
`Pier-<版本>.dmg`，双击打开，再双击 **「安装 Pier.command」**。

安装内容如下，只有菜单栏随登录启动。

- 独立的后台桥接服务（在智能体详情页按需启动）
- 菜单栏程序（复制到 `~/Applications`，出现一个黑白「叠石」图标）

装完后 **Dock 里会出现 Pier 图标**（可以 ⌘Tab 切过去、点 Dock 图标把窗口调出来），
菜单栏顶部同时有一个「叠石」图标。**左键**点图标展开状态面板，**右键**是精简菜单。

![Dock 里的 Pier](docs/dock.png)

如果更希望它只待在菜单栏、不占 Dock，到「设置 → 外观」关掉「在 Dock 中显示图标」即可
（切换立即生效，也可以在 `defaults write com.hu.pier.menubar pier.showInDock -bool false` 里改）。

> 构建使用 ad-hoc 签名、没有做 Apple 公证。第一次打开若被拦下：
> 右键点 app → 打开 → 再点「打开」；或到「系统设置 → 隐私与安全性」点「仍要打开」。

### 方式二：一行命令安装（推荐给开发者）

```bash
curl -fsSL https://raw.githubusercontent.com/alvinhuang0509-design/pier/main/install.sh | sh
```

脚本会自己把仓库取到 `~/pier`，然后装服务 + 菜单栏程序。也可以先 clone 再装：

```bash
git clone https://github.com/alvinhuang0509-design/pier.git ~/pier && sh ~/pier/install.sh
```

- 再次执行同一条命令就是**升级**（同步代码 + 重启服务），幂等
- 不想装菜单栏图标：`sh install.sh --no-menubar`
- 看状态 / 卸载：`sh install.sh --status` / `sh install.sh --remove`
- 换目录或换源：`PIER_DIR=~/other PIER_REPO=<git 地址> sh install.sh`

更多的分步说明见 [换一台 Mac 部署](#换一台-mac-部署)。

## 多智能体桥接（每个智能体一个独立服务）

每个已桥接的智能体跑在**自己独立的桥接服务**里：独立进程、独立端口、独立 launchd 任务。
所以它们可以同时运行，**停止其中一个完全不影响其他智能体**。

| 智能体 | 端口 | launchd 标签 | Base URL |
| --- | --- | --- | --- |
| TeleAgent | 8642 | `com.hu.pier.teleagent` | `http://127.0.0.1:8642/v1` |
| WorkBuddy | 8643 | `com.hu.pier.workbuddy` | `http://127.0.0.1:8643/v1` |
| ChatGPT（通过 Codex） | 8644 | `com.hu.pier.chatgpt` | `http://127.0.0.1:8644/v1` |

安装版共用同一份本机 API Key（`~/.config/pier/api-key`），客户端按端口选择服务。请仅向可信的客户端提供本机密钥，持有者可以消耗已启动服务的额度。


- **WorkBuddy**：凭据读 `~/.dsh/workbuddy-vault/cn/*.json`（DSH 的 dsh-connect-workbuddy
  插件刷新后的明文 token），请求发往 `https://copilot.tencent.com/v2/chat/completions`，
  鉴权是 `Authorization: Bearer <accessToken>`，无需 HMAC 签名；模型目录从 `/v3/config`
  按需拉取（默认 `auto`，失败时标注内置参考目录）。
- **TeleAgent**：沿用 v1 双轮 HMAC-SHA256 签名，读桌面端 `token.json`。

安装脚本始终注册 ChatGPT 的服务配置，其他两项按本机条件安装。各服务可以单独启停。

### ChatGPT 接入与验证

1. 安装后打开「智能体 → ChatGPT」，点「启动」。已在 Codex 中使用 ChatGPT 登录的用户无需再授权。Pier 优先使用 ChatGPT 桌面应用内置的 Codex，找不到才使用独立安装的客户端。登录状态由所选客户端确认。
2. 缺少客户端时点「安装并启动」。Pier 用 npm 将官方 `@openai/codex` 安装到 `~/.config/pier/tools`，随后自动启动。若尚未登录，按浏览器提示完成授权，页面将重新读取状态和模型。若 Codex 使用了其他登录方式，切换前会提示对其他应用的影响。
3. 在兼容客户端填入 `http://127.0.0.1:8644/v1` 和 Pier 自动生成的**本机密钥**。可点「复制完整配置」。省略模型或使用 `auto` 时优先选用 Codex 目录标示的默认项，否则选择首项。指定目录外模型会返回 400。

开发模式可用下列命令启动。先通过官方 `codex login` 登录，并为本机接口设置独立的 `BRIDGE_API_KEY`。默认账号模式仅监听回环地址。自定义 Codex 安装路径可用 `PIER_CODEX_BIN` 指定。

```bash
node server.mjs --provider chatgpt
```

在另一个已设置相同 `BRIDGE_API_KEY` 的终端验证。前两条不请求模型生成，最后一条会使用账号的 Codex 额度。

```bash
curl -sS http://127.0.0.1:8644/healthz
curl -sS http://127.0.0.1:8644/v1/models -H "Authorization: Bearer $BRIDGE_API_KEY"
curl -N http://127.0.0.1:8644/v1/chat/completions \
  -H "Authorization: Bearer $BRIDGE_API_KEY" -H 'Content-Type: application/json' \
  -d '{"stream":true,"messages":[{"role":"user","content":"请回复 OK"}]}'
```

- `/healthz` 通过官方 [App Server](https://developers.openai.com/codex/app-server/) 读取账号类型。`credential.verification=signed_in` 仅说明客户端检测到 ChatGPT 登录。`missing_cli`、`login_required`、`wrong_login` 和 `codex_error` 分别表示缺少程序、待登录、登录方式不匹配和查询失败。本机密钥无效返回 401。模型列表来自所选 Codex 的可见目录，会随客户端版本、账号和工作区变化，可能与 ChatGPT 网页端的模型选择器不同。隐藏项不作为可用模型列出。读取失败时查看 `/admin/stats` 的 `models_error`。
- 每次对话使用独立临时目录和 [Codex 非交互模式](https://developers.openai.com/codex/noninteractive/)，采用只读权限，关闭 shell、插件和联网搜索，不加载个人工具配置。多轮文本按角色传入，支持普通 JSON 和 SSE。客户端收到角色事件后，最终回答以整条消息返回，未提供逐字输出。工具调用、图片、温度和输出 token 限制等参数暂不支持。模型权限与可用额度以实际调用为准。
- 登录与续期由 Codex 负责，Pier 不提取浏览器或桌面端会话，不保存 ChatGPT 登录信息。停止服务不会退出 Codex。若要注销，可在官方客户端退出，其他共享登录的工具也会受影响。
- 仅当明确指定 `--chatgpt-auth api-key` 或 `PIER_CHATGPT_AUTH=api-key` 才启用旧版 OpenAI API 转发，按顺序读取 `OPENAI_API_KEY` 或 `~/.config/pier/openai-api-key`（文件权限 0600）。[此方式独立计费](https://help.openai.com/en/articles/9039756-managing-billing-for-chatgpt-and-the-api-platform)。升级会保留旧文件，默认账号模式不读取它，登录失败也不会切换到付费接口。若不再需要，可自行删除旧密钥文件并在平台撤销。
- ChatGPT 最近 20 条记录只含模型、时间、流式标记、状态、耗时及脱敏错误，不保存对话正文或上游密钥。停止服务后可删除 `~/.config/pier/logs/requests-chatgpt.json` 来清除历史和计数。其他两条桥接仍可能保存正文摘要。
- 账号模式出现 429 时请检查 Codex 额度或稍后重试。流式响应开始后如遇断流，客户端会收到错误事件，统计按失败计数。

### 服务默认不启动

安装只写入 launchd 配置（`RunAtLoad=false`），**不会自动启动任何桥接服务**，也不会随登录启动。
要使用时，在「智能体」页点开对应智能体 → 「启动」，或到「设置 → 桥接服务」逐个启动。
停止状态会持久化（`launchctl bootout` + `disable` + `~/.config/pier/stopped/<agent>`），
重装或重启都不会自己又起来。

### 「API 运行中 / API 已停止」指的是什么

状态仅描述这个智能体的本机服务。上游凭据和模型权限需要单独确认。

- `API 运行中` = 它的端口在应答 `/healthz`，并且返回了正确的服务标识
- `API 已停止` = 它的 launchd 任务被卸载，该端口不再监听；**其他智能体不受影响**

停止会持久化（同时 `launchctl bootout` + `disable`，并写 `~/.config/pier/stopped/<agent>`），
所以重装或重启后不会自己又起来；点「启动」时再 `enable` + `bootstrap` 恢复。

### 单独启停某个智能体

菜单栏面板和智能体详情页提供启停开关，设置页可跳转到对应详情。
详情页把「状态 / 停止 / 重启」合并成同一行——它们本来就是同一个服务的生命周期，
停止后同一位置变成「启动」：

- **停止**：`launchctl bootout gui/<uid>/com.hu.pier.<agent>` —— 只卸载这一个任务。
  （不能用 kill：plist 里配了 KeepAlive，kill 掉会被立刻拉起。）
- **启动**：`launchctl bootstrap gui/<uid> ~/Library/LaunchAgents/com.hu.pier.<agent>.plist`

也可以命令行操作：

```bash
# 只停 WorkBuddy，TeleAgent 不受影响
launchctl bootout gui/$(id -u)/com.hu.pier.workbuddy
curl -s http://127.0.0.1:8642/healthz   # TeleAgent 仍然 ok

# 再启动 WorkBuddy
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.hu.pier.workbuddy.plist
```

停止不会删除任何配置或密钥；服务的标准输出/错误日志在 `~/Library/Logs/Pier/pier-<agent>.out.log`
与 `~/Library/Logs/Pier/pier-<agent>.err.log`（重启 / 系统清理 `/tmp` 都不会丢）。

## 打包成 .app / .dmg（分发给别的机器）

仓库提交了**预编译的 `dist/Pier.app`**（arm64 + x86_64 通用，ad-hoc 签名），
所以新机器不需要 Xcode 也能直接装。要分发给别人或做备份时，打一个 DMG：

```bash
sh bin/build-menubar.sh          # 先编译 .app（改了 Pier.swift 才需要）
sh bin/build-dmg.sh              # 产出 dist/Pier-<版本>.dmg
```

DMG 里是这四样：

| 内容 | 作用 |
| --- | --- |
| `Pier.app` | 菜单栏 + 窗口应用本体（通用二进制） |
| `安装 Pier.command` | **双击即装**：展开内置载荷 → 跑 `install.sh` → 装好后台服务与开机自启 |
| `payload/` | 安装载荷（`server.mjs`、`lib/`、`bin/`、`menubar/`、预编译 `dist/`），离线可用 |
| `README.txt` | 安装 / 首次打开被拦 / 卸载 / 安全边界说明 |

> **为什么不能只放 app**：Pier 是「常驻后台的桥接服务 + 状态仪表盘」，
> `.app` 只是仪表盘。后台服务（`server.mjs` + launchd 启动项）必须装过才有地址可连，
> 否则菜单栏图标会变成「叉」。所以镜像里带的是「app + 一键安装脚本」，不是裸 app。
>
> 只想要 app 的话，直接拖进「应用程序」也能用，但先跑一次安装程序才有完整功能。

脚本会在结束时**挂载镜像做校验**：确认 app 可执行、安装程序与载荷齐全、
打印版本与架构、`hdiutil verify` 检查校验和。构建产物不联网、不依赖第三方工具
（只用 `hdiutil` / `SetFile` / `ditto`，都是系统自带）。

## 快速开始（TeleAgent 示例）

在本机源码目录里开发时：

长期常驻（推荐，装完就有菜单栏图标和开机自启）：

```bash
cd pier
sh bin/install-daemon.sh
```

只想临时跑一下：

```bash
cd pier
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
| GET | `/v1/models` | 当前服务的模型目录，来源与权限因提供方而异 |
| POST | `/v1/chat/completions` | OpenAI 格式，支持 `stream:true`。工具和生成参数支持情况取决于智能体，ChatGPT 账号模式见上文 |

参数：`--provider`（teleagent、workbuddy、chatgpt）、`--port`（默认按服务分配）、`--host`（默认 127.0.0.1）、`--api-key`、
`--default-model`（分别默认 chat-pro、auto、gpt-5.4-mini）、`--min-interval-ms`（默认 1500）。

## 客户端配置（TeleAgent 示例）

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

## TeleAgent 凭据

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
> Pier 只是读取方。改成别的名字会与 TeleAgent.app、DSH 插件的既有配置断开。

### 主密钥：一次性导入，之后无人值守（关键）

桌面端的 `token.json` 是加密的，密钥存在**登录钥匙串**（service `TeleAgent Safe Storage`）。
钥匙串读取是**上下文相关**的：屏幕解锁、有 GUI 会话、且有人能点「始终允许」弹窗时才成功；
在 launchd 后台、锁屏或无 TTY 场景下 `security find-generic-password` 会挂起直到超时（默认 20s → 直接放弃）。

而这个主密钥是**静态的**——它不随 token 轮换。所以只需成功读一次并落盘：

```bash
# 在你自己的 Terminal 里执行一次，弹窗时点「始终允许」
node bin/import-safe-storage-key.mjs
# → 写入 ~/.config/pier/safe-storage.key（0600），不打印密钥内容
```

之后设置环境变量即可完全脱离钥匙串：

```bash
export TELEAGENT_SAFE_STORAGE_PASSWORD_FILE="$HOME/.config/pier/safe-storage.key"
```

相关环境变量：

| 变量 | 作用 |
| --- | --- |
| `TELEAGENT_SAFE_STORAGE_PASSWORD_FILE` | 一次性导入的 0600 主密钥文件（**推荐**） |
| `TELEAGENT_SAFE_STORAGE_PASSWORD` | 直接给主密钥值（仅调试，会留在环境里） |
| `TELEAGENT_DATA_DIR` | 覆盖桌面端数据根目录（默认 `~/.local/share/TeleAgent`） |
| `TELEAGENT_KEYCHAIN_SERVICE` | 覆盖钥匙串 service 名（默认 `TeleAgent Safe Storage`） |

如果 `/healthz` 的 `credential.source` 是 `app:token.json`，说明走的是「桌面端自动续期」这条最好的链。

> 安全提示：`~/.config/pier/safe-storage.key` 等价于该桌面端加密凭据的主密钥，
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
sh bin/install-daemon.sh              # 预检 → 同步代码 → 安装各项服务 → 自检
sh bin/install-daemon.sh --status     # 查看各服务的 launchctl 状态 + healthz
sh bin/install-daemon.sh --remove     # 卸载各启动项（保留配置与运行副本）
sh bin/install-daemon.sh --no-menubar # 只要后台 API，不装菜单栏
```

脚本会自动：检测 node 并记住路径（`~/.config/pier/node-path`，launchd 的 PATH 里通常没有 nvm/homebrew 的 node）、
首次生成随机 `api-key` 并记录稳定 `install-id`。未准备好 TeleAgent 时跳过该项，其他服务可继续安装。
使用 `sh install.sh --status` 回读各端口状态。首次安装后尚未启动的端口不会应答。

**为什么要「装」而不是直接指到工作区**：macOS TCC 把 `~/Documents` 列为受保护目录，
launchd 后台进程读取工作区里的脚本会直接 `Operation not permitted`（退出码 126）。
所以 `install-daemon.sh` 会把代码 rsync 到 `~/Library/Application Support/pier`，
plist 指向那份运行副本；改完工作区代码后再跑一次脚本即可热更新。

安装后的布局：

| 路径 | 作用 |
| --- | --- |
| `~/Library/Application Support/pier/` | 运行副本（launchd 实际执行这份） |
| `~/Library/LaunchAgents/com.hu.pier.<provider>.plist` | 独立后台服务，按需启动 |
| `~/Library/LaunchAgents/com.hu.pier-menubar.plist` | 菜单栏程序启动项（登录自启） |
| `~/Applications/Pier.app` | 菜单栏小程序 + 窗口应用（通用二进制，无第三方依赖） |
| `dist/Pier-<版本>.dmg` | （可选）`sh bin/build-dmg.sh` 产出的安装镜像，含一键安装程序与离线载荷 |
| `~/.config/pier/safe-storage.key` | 0600，safeStorage 主密钥 |
| `~/.config/pier/api-key` | 0600，客户端访问密钥（随机生成） |
| `~/.config/pier/openai-api-key` | 0600，仅旧版 api-key 模式使用的 OpenAI 上游密钥 |
| `~/.config/pier/install-id` | 0600，本机稳定 install_id |
| `~/.config/pier/node-path` | 0600，launchd 用的 node 绝对路径 |
| `~/Library/Logs/Pier/pier-<agent>.out.log` / `.err.log` | 日志（持久保存） |

启动脚本 `bin/launch.sh` 把密钥从 0600 文件读出来再 exec node，**敏感值不写进 plist**。
crash 后 launchd 会在 `ThrottleInterval`（10s）后自动拉起 —— 已实测 `kill -9` 后新 pid 接管、
`/healthz` 仍是 `app:token.json`。

> `--host` 默认就是 `127.0.0.1`，只监听本机回环。**不要**改成 `0.0.0.0` 而不设 `--api-key`。

## 菜单栏面板

装完后屏幕右上角菜单栏会有一个 **栈桥**图标（和 App 图标同形，按 16px 比例加粗）。
界面没有颜色，状态靠**端点自己变形**表达：

| 端点 | 含义 |
| --- | --- |
| 实心圆点 + **呼吸**（图标明暗缓慢起伏） | 服务正常，凭据可用 |
| 空心圆环 | 凭据还有不到 3 天过期 |
| 三角 | 端口通但凭据有问题（token 解不开 / 未登录） |
| 打斜杠 | 服务没起来（端口不通） |

图标反映**任一桥接服务**的状态：只要其中一个本机服务在跑就按运行中显示，
不会因为另一个没开就画斜杠。**运行中时会呼吸**（图标明暗在 42%–100% 之间缓慢起伏，约 2.4s 一个周期），
停止后恢复静止，一眼能看出「活着」还是「停了」。

图标是模板渲染的（`isTemplate = true`），由系统按菜单栏明暗自动着色，永远是单色；
鼠标悬停可以看到具体状态的文字说明。

![菜单栏四态图标](docs/menubar-states.png)

（从左到右：正常 / 凭据将到期 / 凭据异常 / 服务未运行。这张图可用
`PIER_STATUS_PREVIEW=/tmp/status.png ./dist/Pier.app/Contents/MacOS/Pier` 重新生成。）

点一下展开面板（320×450，浅色简洁风，全部中文），**点面板外任何地方就会收起**（不用再点图标）；右键点图标是精简菜单。
面板从上到下三块：

![菜单栏面板](docs/panel.png)

| 区块 | 内容 |
| --- | --- |
| 服务 | 当前智能体名、Base URL（可复制）、端口、**模型**（只显示当前默认的那一个，如 `快速 · fast-model`）、限流、队列、运行时长 |
| 凭据 | 来源（`app:token.json` / YAML / 环境变量）、到期时间与剩余天数 |
| 最近请求 | 最近 4 条的时间、模型、状态码、耗时；有失败时补一行错误计数。请求历史**持久保存**在 `~/.config/pier/logs/requests-<agent>.json`，重启服务/重启电脑都不丢（每个智能体保留最近 20 条，含请求与返回摘要） |

底部一排：日志 / 启动·停止 / 重启 / 退出。右键点图标是精简菜单。
面板按**当前在运行的那个智能体**展示（都没跑时显示你聚焦的那个），
所以 WorkBuddy 开着时面板显示的是 WorkBuddy 的地址、凭据和模型。
「本机 API Key」卡片已从面板移除——密钥只在主窗口「凭据」页查看/复制/重新生成。

- 面板可见时每 15 秒刷新一次；`/admin/stats` 只在面板打开时拉取，关掉就只剩 `/healthz` 轻量探测。
- 密钥**只写剪贴板，界面不显示完整值**。
- **「重新生成」只作用于本机**：重写 `~/.config/pier/api-key`（0600）并 `launchctl kickstart` 重启服务，
  不触碰 TeleAgent 账号凭据、不向上游轮换任何东西；已填过旧密钥的客户端需要换成新密钥。
- 想看面板长什么样又不想占屏：`PIER_SNAPSHOT=/tmp/panel.png ./Pier.app/Contents/MacOS/Pier` 会离屏渲染一张 PNG 后退出。

不想用 GUI 就 `--no-menubar`，或者直接 `--remove` 后只留后台服务。

## 窗口应用（v1.4.0）

菜单栏面板只适合快速扫一眼；要细看凭据、模型和请求记录时，用**主窗口**：

- **打开方式**：在 Finder / 程序坞里双击 `Pier.app`，或菜单栏图标**右键**（Control + 左键）
  菜单里选「打开 Pier」。菜单栏图标**左键**仍然是面板。
- 单实例：app 常驻在菜单栏，再次双击只是请已运行的这份把窗口打开，不会多出第二个图标。
- 单独一个 `NSWindow`，标题栏只显示 `Pier`（不再附带 Base URL 副标题），可缩放 / 最小化 / 关闭，
  默认 820×580、最小 720×520，位置和尺寸记在 `PierMainWindow`，下次打开回到原处。
- 关掉窗口不退出程序（后台服务与菜单栏照常工作）；再点「打开 Pier」是新窗口。
- 窗口打开期间同样每 15 秒刷新一次；窗口和面板都没开时只做 `/healthz` 轻量探测。

![窗口应用：智能体](docs/window-agents.png)

点「重新扫描」会进入独立的扫描状态页（进度条 + 实时发现），扫完才呈现结果：

![智能体扫描状态页](docs/window-agent-scan.png)

左侧竖排 5 页，右侧是选中页的内容（每页只有标题、不再带副标题说明）：

| 页 | 内容 |
| --- | --- |
| 智能体 | 在「可配置」分组选择服务，详情页提供连接信息、密钥设置、启停和日志。ChatGPT 使用官方 Codex 账号登录。 |
| 凭据 | 顶部切换条选择查看哪个智能体；上游凭据来源、到期、人话状态；「客户端接入」卡把**请求路径和 API Key 放在一起**，各自带复制图标；重新生成会轮换本机 Key |
| 模型 | 按智能体各一张卡；**模型清单默认收起，点卡片头展开、再点收起**（头行显示 API 状态 / 模型数 / 地址）；底部是桥接层限制（SSE 流式、纯对话、串行 1 并发、最小间隔 ≥1500ms） |
| 请求 | 最近请求表（时间 / 智能体 / 模型 / 流式 / 状态 / 耗时），按来源智能体区分调用，撑满卡片、指标列右对齐等宽；**点某条记录可展开看请求内容（角色 + 文本）、返回内容、思考过程与 token 用量**，再点收起；失败行下方内联错误原因；空态/加载骨架/失败重试齐全；表下汇总「共 N 次 · 失败 M · 平均 x.xs」 |
| 设置 | 纯概览页，不重复业务操作：桥接服务状态一览（点某个智能体跳到它的详情页启停）、外观（Dock 图标）、关于（版本 / 配置文件 / 限流 / 仅本机回环） |

点「智能体」页里的 TeleAgent 行，进入它自己的配置页（接入信息在这里，不在页面顶部）：

![智能体配置页](docs/window-agent-detail.png)

请求页长这样：

![窗口应用：请求](docs/window-requests.png)


想离屏看某页长什么样（不占屏、不需要录屏权限）：

```bash
PIER_WINDOW_SNAPSHOT=/tmp/win.png PIER_WINDOW_PAGE=requests \
  ~/Applications/Pier.app/Contents/MacOS/Pier   # 渲染一张 PNG 后退出
```

`PIER_WINDOW_PAGE` 取 `overview` / `agents` / `credential` / `models` / `requests` / `settings`。

想核对「有数据」时表格与列表的排版（离屏环境里本来没有真实请求）：

```bash
PIER_DEMO=1 PIER_WINDOW_SNAPSHOT=/tmp/win.png PIER_WINDOW_PAGE=requests \
  ./dist/Pier.app/Contents/MacOS/Pier
# PIER_DEMO=failed  灌入「统计读取失败」态
# PIER_APPEARANCE=dark  强制深色外观，用来核对深色对比度
```

界面规范（字号 3 档、圆角 2 档、四态语义色、组件与动效规范）与逐页改进记录见
[docs/ui-optimization.md](docs/ui-optimization.md)。

## 首次引导（v1.3.0）

第一次双击 `Pier.app`（本机还没有 API Key 时），主窗口变成一个固定 560×520 的引导流程；
完成或退出引导后恢复成可缩放的主窗口。已装过 Key 的机器不受影响。

四步引导，底部固定 footer（日志 / 配置 / 重启 / 退出全程可用）：

| 步骤 | 内容 |
| --- | --- |
| 开始 | Pier 图标 + 两句话说明：扫描只读本机应用与配置目录的存在性，不联网、不读内容；「扫描本机智能体」或「手动添加」 |
| 扫描 | 逐项检查本机路径，并检查 ChatGPT 所需的官方 Codex 客户端 |
| 选择 | 选择 TeleAgent、WorkBuddy 或 ChatGPT。后两项直接进入对应详情页 |
| 配置 | 面包屑（本机智能体 → TeleAgent → 暴露配置）；只读 Base URL + 复制；API Key **只显示掩码**（`cb_••••••••QZX3`，不暴露任何原文）+ `doc.on.doc → checkmark` 1.2s 复制反馈；「重新生成」带 NSAlert 二次确认；可折叠的 curl 示例；点「完成并启动」前实测 `/healthz` |

- 安全边界：扫描**只做存在性检查**（`FileManager.fileExists`），不解析、不打印、不复用任何凭据文件；
  引导全程不发起 chat 请求。
- 快速核对某一页（同主窗口快照钩子）：

  ```bash
  PIER_OPEN_WINDOW=1 PIER_WINDOW_SNAPSHOT=/tmp/ob.png PIER_WINDOW_PAGE=config \
    ~/Applications/Pier.app/Contents/MacOS/Pier
  # PIER_WINDOW_PAGE 取 empty / scanning / results / config
  # 结果页想带真实扫描行：再加 PIER_FINDINGS=1
  ```

引导态窗口固定 560×520，视觉重心居中：

![首次引导：暴露配置](docs/onboard-config.png)

交互与视觉规格的完整定义在 <docs/ui-flow.md>；现行视觉规范（字号/间距/圆角/语义色/
组件/动效）与逐页改进记录在 <docs/ui-optimization.md>。

## 应用图标

![Pier 图标](icon/AppIcon-1024.png)

一个「栈桥拱 + 桥头灯」：一段开口朝右的粗圆弧 + 一个端点圆点。

- **C** = Pier，也是这个工具的读法（一声「C」一样的短促提示）
- **圆点** = 端点：能力就在这个位置，客户端从这里取
- 圆弧开口朝右，正好把视线引向那个点

规格：满版 squircle（512 视口、圆角 112）、米白底 `#F4F3EE` + 深墨绿 `#1B3A34`；
圆弧半径 118、描边 44、右侧开口 60°，端点圆点半径 21。双色平涂，无渐变、无阴影。矢量源在 [`docs/icon-source/`](docs/icon-source/)：

| 文件 | 用途 |
| --- | --- |
| `pier-light.svg` | 主版（浅底，App 图标 / Dock / Finder） |
| `pier-dark.svg` | 深色版（反相，需要深底时用） |
| `pier-mono.svg` | 透明底单色版（菜单栏 / 状态栏 / favicon） |
| `pier-16.svg` | 16px 专用重绘（菜单栏按它的比例加粗） |

- 落地路径：`icon/AppIcon.icns` 与 `icon/AppIcon-1024.png` 是**定稿资产**，直接入库；
  `bin/build-menubar.sh` 会把 `.icns` 拷进 `Contents/Resources/` 并写 `CFBundleIconFile`。
- `bin/make-icon.swift` 是同一套几何的可复现实现（改版时重新导出用），
  与定稿资产逐像素对齐，CI 不会覆盖已定稿的图标。
- **菜单栏图标**用同一图形的 16px 专用比例（描边 ≈ 18% 边长）做成模板图
  （`isTemplate = true`，由系统按菜单栏明暗着色），四态**让端点自己变形**：

| 端点 | 含义 |
| --- | --- |
| 实心圆点 | 服务正常，凭据可用 |
| 空心圆环 | 凭据还有不到 3 天过期 |
| 三角 | 端口通但凭据有问题 |
| 打斜杠 | 服务没起来 |

应用内（侧边栏、状态面板、引导页）也用同一个栈桥标记，纯灰度绘制，
不把图标里的米白与墨绿带进界面。

## 换一台 Mac 部署

每台机器各自独立登录、各自一套配置，互不共用凭据。**最省事的是两条命令**：

```bash
git clone https://github.com/你的账号/pier.git ~/pier
sh ~/pier/install.sh
```

只使用 ChatGPT 时按上面的接入步骤操作即可。以下步骤专用于 TeleAgent。

1. 新 Mac 上装 **TeleAgent.app** 并登录（这是凭据来源，不登录就没有 `token.json`）。
2. 装 Node.js。若 node 不在标准 PATH，可 `export TELEAGENT_NODE=/path/to/node`，
   或把路径写进 `~/.config/pier/node-path`。
3. 在该 Mac 的**终端里**跑一次（会弹一次钥匙串授权，点「始终允许」）：
   ```bash
   node bin/import-safe-storage-key.mjs
   ```
   缺少必要文件时安装程序会跳过 TeleAgent。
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
npm test
```

测试为各服务启动独立本机进程，使用临时目录和隔离的模拟上游，不读取个人账号或产生 API 费用。

## 与 `dsh-connect-teleagent` 的关系

| | 插件 `dsh-connect-teleagent` | Pier |
| --- | --- | --- |
| 服务对象 | 仅 DSH 内部 LLM provider | 任意 OpenAI 兼容客户端 |
| 传输 | DSH `LlmAdapter` 进程内 | HTTP `http://127.0.0.1:8642/v1` |
| 凭据 | `~/.dsh/.credentials.yaml` | 同一份（只读） |
| 签名 | `lib/sign.js`（v1） | 同文件原样复用 |

两者可同时存在；插件负责 DSH 内对话，Pier 负责对外共享，互不干扰。
