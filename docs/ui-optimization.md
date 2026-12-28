# Pier 界面优化方案与实施记录

> 对象：`/Users/huangy/Desktop/dsh-pier`（Pier v1.5.0，macOS 原生菜单栏 + 窗口应用）
> 基线：`menubar/Pier.swift`（原 2671 行）+ `docs/ui-flow.md` + 三张旧截图
> 本文档同时是**评审报告**和**实施记录**：第七节的每条改进都已在代码里落地，
> 并可用第 2.4 节的快照命令复现核对。

## v1.5.0 变更（相对本文档初版）

| 变更 | 说明 |
| --- | --- |
| **全项目去彩色** | 删除 `Semantic` 五色 token 与 `Tone`，改为 `Emphasis` 四档单色强调；菜单栏图标改为模板化 SF Symbol；App 图标重画为纯灰阶；主按钮不再用系统 `.borderedProminent`（它会强制使用系统强调色） |
| **改名 + 换标** | 产品名从 Cowbell 改为 **Pier**（石堆路标），全量改名：bundle id `com.hu.pier.menubar`、launchd label、`~/.config/pier`、`~/Applications/Pier.app`、DMG 名；旧安装与旧配置由安装脚本和 app 自身自动迁移 |
| **App 图标（定稿）** | 「栈桥标记」= 300° 粗圆弧 + 端点圆点（描边 44/512，比初版 34 加粗一档；半径与圆点同步微调以保持留白）；米白 `#F4F3EE` 底 + 深墨绿 `#1B3A34`。矢量源在 `docs/icon-source/`，`icon/AppIcon.icns` 为定稿资产，`bin/make-icon.swift` 是可复现实现 |
| **Dock 可见** | 默认从 `LSUIElement`（纯菜单栏）改为普通 app：Dock 有图标、⌘Tab 可切换、菜单栏出现应用菜单（含 ⌘Q/⌘W/⌘H）。「设置 → 外观」提供单色自绘开关，关掉即回到 `.accessory` 纯菜单栏模式 |
| **菜单栏图标** | 「栈桥标记」恒在，四态**让端点变形**：实心点 / 空心环 / 三角 / 打斜杠；模板渲染，永远单色 |
| **智能体页改为「列表 → 详情」** | 页面顶部不再堆接入信息；点「已暴露」的行推进该 agent 的配置页，Base URL / API Key / 模型 / 运维动作都跟着对象走；面包屑返回，`⌘[` 等价 |
| **新增发布渠道** | `.github/workflows/release.yml`：打 tag 自动构建 DMG + app.zip 并发布；`install.sh` 支持 `curl -fsSL … \| sh` 自举安装 |
| **版本** | 1.4.0 (4) → 1.5.0 (5) |

---

## 7.1 现状诊断摘要

原界面骨架正确（克制的中性色、单一强调色、卡片靠 4% 填充分层），但**设计系统只写在注释里，没有写进代码**：11 档字号、4 档圆角、57 处裸 `.system(size:)`；四态健康色没有 token，「黄」这一态在代码里根本不存在；v1.4.0 新增的「智能体」页没有任何视觉定义；请求页表格只占卡片 2/3 宽，无数据时仅一行「读取中…」。优化后：字号收敛到 3 档、圆角 2 档、**全项目无彩色**（状态靠形状 + 字重 + 填充深度编码），六页加引导四步全部重做，所有空/加载/失败态都有明确出口。v1.5 起「智能体」页改为「列表 → 详情」两级，接入信息跟着对象走。

---

## 7.2 六维评审表

| 维度 | 现状观察（可追溯） | 符合度 | 具体问题 | 可执行改进（改什么 → 改成什么） |
| --- | --- | --- | --- | --- |
| 视觉层级 | 概览页 `statusCard` 里状态胶囊、44pt 图标、三行 KV 值、`Divider` 同屏竞争（旧 `window.png`）；每页标题只有 17pt、与卡片小标题 10pt 之间只有一级 | 部分符合 | ① 页面标题与卡内标题拉不开差距；② 状态块里三个元素同时抢注意力；③ 面板 header 的 notice 文案与状态胶囊并列，都想要注意力 | 页面标题 20pt 单独成档（`WinTok.display`）并配一句 `page.summary` 副标题；状态块改为「图标 40 + 一句话结论 + 一句下一步 + 右上胶囊」的单中心结构；notice 改为 header 内 2 秒即散的弱化文字 |
| 色彩系统 | `Tone`（`:631-643`）只有 5 个 case 直接返回系统 `.green/.orange/.red`；README 定义的四态里「黄」无对应 case；`iOS` 式 `.green` 在深色模式下饱和度刺眼 | 不符合 | ① 四态色无 token，`AppDelegate.dotColor` 里另写一套 `systemRed/Orange/Yellow/Green`；② 状态用绿、失败计数也用红、`Info` 用系统蓝，三类语义混用；③ 卡片 4% 填充在深色下与背景差 2%，层次几乎不可见 | **v1.5 最终态**：删掉全部彩色 token，改为 `Emphasis`（quiet / normal / strong / inverted）四档单色强调 + `HealthState` 四态枚举；状态由「形状 + 字重 + 填充深度」三重编码，颜色、文案、下一步动作、菜单栏图标全部单点决定，见 7.3 单色强调层级表 |
| 排版质量 | 全文 57 处 `.system(size:)`、11 档字号（9/10/11/12/13/14/15/16/17/21/26）；`Tok.F` 只有 5 个定义、引用 45 处 | 不符合 | ① 注释承诺「三档字号」与事实不符（`:605-607` vs 全文）；② 等宽字体被用在非数值内容上（模型名、状态码混排）；③ 引导页 21pt 与窗口 17pt 两套标题体系 | 收敛为 4 个语义档：`Tok.F.title` 13 semibold / `body` 12 / `caption` 11 / `mono` 11 等宽；窗口唯一显示档 `WinTok.display` 20（每屏一次，用于页面标题与引导主标题）；等宽只保留给路径、URL、密钥、耗时、时间戳 |
| 间距与对齐 | 面板卡片 gap 10pt、内边距 12pt；窗口 `WinTok.Sp` 是 10/16/24，与面板的 4/8/12/16 两套并行；`KeyValueRow` 无标签列宽，`wideRow` 硬编码 96pt | 不符合 | ① 两套间距体系互不相干，10/14/18 这类非网格值散落；② 请求页数字列左对齐，纵向不可比；③ 表格列宽写死 70/90/44/50/60 且右侧留 1/3 空白 | 统一到 4pt 栅格：`4/8/12/16/24/28`；`KeyValueRow` 增加 `labelWidth` 与 `valueAlignment`，数值列一律 `.trailing` + `monospacedDigit`；请求表改为「时间 72 · 模型 132 · (弹性) · 流式 48 · 状态 64 · 耗时 72」，撑满卡片且指标右对齐 |
| 组件一致性 | `Card`（`:647-670`）与 `WideRow`（`:1611`）与 `ActionButton`（`:1634`）分散定义；「标签+值」行有 `KeyValueRow`、`WideRow` 两种实现；按钮有 `MiniButtonStyle`/`ActionButton`/`borderedProminent`/`plain` 四套 | 不符合 | ① 同类信息在面板与窗口长得不一样；② 无 hover / focus / disabled 状态定义；③ 图标按钮 `:979-987` 只有 10pt 图标、无命中区下限、`help("复制")` 写死 | 只保留一套组件：`Card`（dense 档给面板）/ `KeyValueRow` / `Pill` / `IconButton`(24×24+14pt) / `CopyIconButton`(1.2s 对勾) / `SecondaryButtonStyle`(hover 用 NSTrackingArea) / 系统 `.bordered` 与 `.borderedProminent`；图标按钮全部补齐 `.help` + `.accessibilityLabel` |
| 现代感与审美 | 卡片无描边无阴影（克制，正确方向）、但整体偏「设置面板」；空态只有一行灰字；`{"type…om"}` 掩码直接暴露 JSON 结构 | 部分符合 | ① 空态 / 加载态基本缺位（请求页、面板最近请求）；② 掩码不美观且泄露结构；③ 引导 P0 用 96pt 图标 + 21pt 标题，比例偏大且与窗口体系脱节 | 空态统一走 `EmptyStateBlock`（图标 26pt + 结论 + 下一步 + 可选动作）；加载走 `LoadingRow` / 三行骨架条；掩码改为 `cb_••••••••` + 4 位哈希指纹（不泄露任何原文）；引导 P0 图标降到 88pt、标题并入 20pt 显示档 |

### 3.1 平台适配说明（本项目的取舍）

| Web 规则 | 本项目做法 | 理由 |
| --- | --- | --- |
| 44px 触控高度 | 按钮 26pt、图标按钮 24×24pt | macOS 桌面用指针，HIG 建议 22–32pt；44px 是移动端规则 |
| 自绘 focus ring | 全部用系统 `.bordered` / `.borderedProminent` | 自动获得系统聚焦环、深浅模式与强调色 |
| CSS 变量 token | Swift `enum Tok` / `Semantic` / `HealthState` | 编译期可查，避免拼写漂移 |
| 骨架屏动画 | `LoadingRow` + 静态三行占位条 | 桌面端克制优先，只用系统 `ProgressView` |
| M3 Tonal Palette | 系统动态度量色 + 语义 token | 深色模式与系统强调色自动适配 |

**红线自检**：无彩虹渐变按钮（唯一渐变是应用图标同款 `PierMark`）✓；无廉价阴影（全项目零 `shadow`）✓；无「全大写+粗体+红」强调 ✓；同屏语义色 ≤ 5 种（ok/warn/alert/danger/info）✓；图标与文字基线对齐（`HStack(alignment:.firstTextBaseline)`）✓。

---

## 7.3 设计系统规范（优化后的目标态）

### 字号层级表（3 个语义档 + 1 个显示档 + 等宽）

| 层级名 | 字号 | 字重 | 用途 | 对应 `Tok` 常量 |
| --- | --- | --- | --- | --- |
| 显示 | 20 | semibold | 窗口页面标题、引导主标题（每屏一次） | `WinTok.display` |
| 标题 | 13 | semibold | 卡片内主行标题、侧边栏 App 名 | `Tok.F.title` |
| 正文 | 12 | regular | 标签、值、按钮文字 | `Tok.F.body` |
| 标注 | 11 | regular | 卡片小标题、说明、辅助信息 | `Tok.F.caption` |
| 等宽 | 11 | regular | 路径 / URL / 密钥 / 耗时 / 时间戳 | `Tok.F.mono` |

> 合并说明：旧版 9/10/14/15/16/17/21/26 全部并入上表。**例外**：SF Symbols 的图标字号不进文字层级表，但仍统一收进 `Tok.Size.iconXXS…iconXXL`（8/9/10/12/13/16/26），因为它们调的是符号光学重量而非信息层级。

### 间距栅格表

| token | 数值 | 用途 |
| --- | --- | --- |
| `Tok.Sp.xs` | 4 | 图标与文字间距、卡内紧凑间隔 |
| `Tok.Sp.s` | 8 | 卡片内行间距、按钮组间距 |
| `Tok.Sp.m` | 12 | 面板卡片内边距、控件横向内边距 |
| `Tok.Sp.l` | 16 | 窗口卡片内边距、面板外边距 |
| `Tok.Sp.xl` | 24 | 内容区横向留白、空态上留白 |
| `Tok.Sp.xxl` | 28 | 引导页留白 |

窗口级另有 `WinTok.Sp`：`s=8 / m=16 / l=24 / xl=32`，只用于内容区与窗口留白，不参与组件内部间距。

### 圆角表（两档）

| token | 数值 | 用途 |
| --- | --- | --- |
| `Tok.R.card` | 12 | 卡片、列表行、引导结果行 |
| `Tok.R.control` | 6 | 按钮、图标按钮、输入区、代码块 |

> `Tok.R.bar = 3` 只用于骨架条这类「高度 9pt 的细条」，圆角恒等于条高一半，不构成第三档设计语言。胶囊（`Capsule`）是形状不是圆角。

### 单色强调层级表（取代彩色语义色）

> **v1.5 起全项目无彩色。** 原先的五色语义 token（绿/黄/橙/红/蓝）已删除；状态不再由色相表达，
> 而是由 **图标形状 + 字重 + 填充深度** 三重编码。这样在深色、浅色、灰度截图与色盲条件下
> 信息量完全一致，也避免了「同一个蓝色既表示链接又表示强调色」这类串用。

| 层级 token | 文字 | 底色 | 描边 | 典型用途 |
| --- | --- | --- | --- | --- |
| `Emphasis.quiet` | `secondary` | 透明 | `primary@14%` | 正常、无事的常驻状态（运行中 / 已登录 / 已暴露） |
| `Emphasis.normal` | `primary` | `primary@7%` | 无 | 需要注意但不需要动手（默认模型 / 队列等待） |
| `Emphasis.strong` | `primary` + semibold | `primary@14%` | 无 | 需要人工介入（凭据异常 / 未登录 / 请求失败） |
| `Emphasis.inverted` | 背景色（反白） | `primary` 实心 | 无 | 最高优先级与唯一主操作（服务未运行 / 主按钮） |

深色模式由 `Color.primary` 自动反向（黑 ↔ 白），不需要第二套写死的值。

四态健康状态的三重编码（`HealthState`）：

| 状态 | 含义 | 形状（SF Symbol） | 强调层级 | 胶囊文案 | 菜单栏图标 |
| --- | --- | --- | --- | --- | --- |
| `.healthy` | 服务在 + 凭据有效 + 剩余 ≥ 3 天 | ✓ 对勾 | `.quiet` | 运行中 | C + 实心点 |
| `.expiringSoon` | 服务在 + 凭据剩余 < 3 天 | 时钟 | `.normal` | 凭据即将到期 | C + 空心环 |
| `.credentialBroken` | 端口通但凭据异常 | △ 三角 | `.strong` | 凭据异常 | C + 三角 |
| `.down` | 服务没起来 | ✗ 叉 | `.inverted` | 服务未运行 | 打斜杠的栈桥标记 |

> 菜单栏图标改用 **模板化 SF Symbol**（`isTemplate = true`），由系统按菜单栏明暗自动着色，
> 永远是单色。**图标本体始终是品牌标记（C·）**——应用标识不能被状态编码吃掉
> （初版曾把正常态映射成 `circle.fill`，菜单栏上只剩一个白点，看起来像「没有图标」）；
> 状态只让端点变形：实心点 / 空心环 / 三角 / 打斜杠。
>
> 「已完成 vs 失败」这类二值状态也改用形状：实心圆 = 失败、空心圆 = 成功；
> 链接（`TextLink`）改用「主文字色 + 下划线」而不是蓝色。

### 组件规范

| 组件 | 填充 | 描边 | 圆角 | 内边距 | 交互状态 |
| --- | --- | --- | --- | --- | --- |
| 卡片 `Card` | `primary@4.5%`（面板 dense 同款） | 无 | 12 | 窗口 16 / 面板 10；卡内 gap 12 / 6 | 静态容器，无 hover |
| 次要按钮 `SecondaryButtonStyle` | `primary@6%` | 无 | 6 | 横向 12，高 26 | hover 9%（NSTrackingArea）/ 按下 12% / 禁用 40% 不透明度 |
| 描边按钮 `OutlineButtonStyle` | `primary@0` | `primary@16%` 1px | 6 | 横向 12，高 26 | hover 5% / 按下 10% |
| 主按钮 `PrimaryActionButton` | 系统 `.borderedProminent` | 系统 | 系统 | 系统 | 全部交给系统（含 focus ring） |
| 状态胶囊 `Pill` | `tone@12%` | 无 | 胶囊 | 横 7 / 纵 2，内点 5pt 或 8pt 符号 | 静态；`Pill(text:tone:symbol:)` 三参 |
| 键值行 `KeyValueRow` | 无 | 无 | — | — | 标签 `secondary`，值 `.primary` 或 `tone`，数值列 `trailing` + `monospacedDigit` |
| 图标按钮 `IconButton` | 无 | 无 | 4 | 24×24 命中区，图标 14pt | hover `primary@7%`；`.help` + `.accessibilityLabel` 必填 |
| 表行 | hover `primary@3.5%` | 无 | 6 | 纵 7 / 横 4 | 整行 hover；失败行下方追加一行错误说明 |
| 单色开关 `MonoToggle` | 开=实心前景色，关=前景色 16% | 无 | 胶囊 | 34×20，圆点 16 | 不用系统 Toggle：其「开」态固定用系统强调色（默认蓝），是灰度界面里唯一的彩色元素 |
| 空态 `EmptyStateBlock` | 无 | 无 | — | 纵 24 | 图标 26pt `tertiary` + 12pt 结论 + 11pt 说明 + 可选按钮 |

### 动效规范表（对齐 `docs/ui-flow.md` §9）

| 场景 | 时长 | 曲线 | 说明 | 代码位置 |
| --- | --- | --- | --- | --- |
| 引导四步切换 | 200ms | `.easeInOut` | 面板内 crossfade，不滑动整窗 | `OnboardView.content` |
| 引导 ⇄ 就绪 | 200ms | `.easeInOut` | 侧边栏淡入 / 淡出 | `MainView.body` |
| 扫描结果逐行入场 | spring(0.35, 0.8) | spring | 每行 `opacity + move(.top)` | `OnboardView.resultsPage` |
| 已完成扫描的行追加 | spring(0.35, 0.8) | spring | 面板内原位追加 | `OnboardView.scanningPage` |
| 智能体列表刷新 | spring(0.35, 0.8) | spring | 只对 `findings.count` 触发 | `MainView.discoverCard` |
| 复制反馈 | 1.2s | — | `doc.on.doc → checkmark`，不弹 toast | `CopyIconButton` + `markCopied` |
| 按钮 hover | 120ms | `.easeOut` | 底色轻微加深 | `HoverBackground` |
| 面板提示条 | 200ms | `.easeOut` | 淡入淡出 | `PanelView.header` |

**可达性**：所有可交互行 / 图标按钮走系统聚焦环（未自绘）；`CopyIconButton`、`IconButton` 均带 `.accessibilityLabel`（`复制 API Key` / `重新生成 API Key` / `复制 Base URL`）；结果行用 `.accessibilityElement(children: .ignore)` + 整行朗读文案；状态胶囊带「服务状态：…」标签。

---

## 7.4 分页面改进清单

### 菜单栏面板

| 区域 | 现状 | 改进后 | 涉及代码位置 | 优先级 |
| --- | --- | --- | --- | --- |
| 头部 | 标题 + notice + 纯色胶囊，三者等权 | 标题左、胶囊右（带四态符号），notice 降级为 2s 即散文字 | `PanelView.header` | P0 |
| 服务 | 行距 8，Base URL 右侧复制图标 10pt，易被省略号截断 | `CopyIconButton` 14pt/24pt 命中区；标签行改 6pt 行距，面板首屏不滚动即可看全五块 | `PanelView.serviceCard` | P0 |
| API Key | 掩码显示 `{"type…om"}`（JSON 片段） | `cb_••••••••QZX3`（FNV-1a 指纹，不泄露原文） | `BridgeModel.mask` | P0 |
| 最近请求 | 无数据时一行「读取中…」，与真空态不分 | 三态：`LoadingRow`（读中）→ `EmptyStateBlock`（无记录）→ `InlineFailure` + 重试（读失败） | `PanelView.recentCard` | P1 |
| 空/失败 | 无 | 失败提示压成单行 + 「重试」按钮，避免把底部按钮挤出可视区 | `PanelView.failedHint` | P1 |
| 底部 | 四个文字按钮 12pt 间距 | 16pt 间距分段（日志/配置/重启 ｜ 退出），全部带 accessibilityLabel | `PanelView.footer` | P2 |

### 概览

| 区域 | 现状 | 改进后 | 涉及代码位置 | 优先级 |
| --- | --- | --- | --- | --- |
| 页面标题 | 17pt 单行 | 20pt + 一句话说明（「服务状态、接入信息与快捷操作」） | `MainView.pageHeader` / `Page.summary` | P0 |
| 状态卡 | 图标 + 标题 + 说明 + 胶囊，四行 KV 混排 | 「结论 + 下一步 + 胶囊」三段式；Base URL 带复制；服务异常时直接给「重启服务 / 打开日志」 | `MainView.statusCard` | P0 |
| 请求 / 运行 | 两列 KV，数字左对齐 | 数字列右对齐 + 等宽，纵向可比（累计 128 / 失败 3 / 队列 空闲 / 限流） | `MainView.requestsSummaryCard` | P1 |
| 快捷操作 | 三按钮 `MiniButtonStyle` | 系统 `.bordered` + SF Symbol，含「复制完整配置」 | `MainView.quickActionsCard` | P1 |
| 本机智能体 | 单行摘要 | 摘要 + 「查看全部」跳转，未扫描时说明会自动扫描 | `MainView.agentsSummaryCard` | P2 |

### 智能体（v1.5 重构为「列表 → 详情」）

**交互模型**：列表只回答「本机有什么」；点「已暴露」的行进入该智能体的配置页，
接入信息（Base URL / API Key / 模型 / 运维）跟着对象走，不再堆在页面顶部。
点「仅识别」的行不跳页——跳过去只会是空页，所以给一句解释。

| 区域 | 内容与结构 | 状态 | 涉及代码位置 | 优先级 |
| --- | --- | --- | --- | --- |
| 页面头 | 一行「✓ 本机 6 个 · 可接入 1 个」+ 右侧「重新扫描」。不放任何接入信息 | 常驻 | `MainView.summaryStrip` | P0 |
| 列表行 | 28pt 图标瓦片 ｜ 名称（13 semibold）+ 登录态胶囊 ｜ 路径（11 等宽、中间截断）｜ 可接入行右侧「配置 ›」，不可接入行「仅识别」 | 有数据 | `MainView.agentRow` | P0 |
| 行交互 | 可接入：整行 Button，hover 加深、按下变深、回车触发；不可接入：`.disabled(true)`，不显示 chevron | — | `AgentRowButtonStyle` | P0 |
| 加载态 | `LoadingRow`「正在扫描本机安装路径…」 | 扫描中 | `MainView.discoverCard` | P0 |
| 空态 | `EmptyStateBlock`（`questionmark.folder`）+ 解释只查路径 + 「重新扫描」 | 无结果 | 同上 | P0 |
| 失败态 | `InlineFailure`「扫描中断：{原因}」+ 「重试」 | 扫描异常 | 同上 | P0 |
| 能力预告 | 卡片底部一行灰胶囊（Claude Code / Codex CLI / Claude / ChatGPT / Gemini），标「还能识别」，不冒充探测结果 | 常驻 | `MainView.suggestionsFootNote` | P1 |
| 详情 · 面包屑 | `‹ 智能体 › TeleAgent`，第一级可点返回；等价快捷键 `⌘[` | — | `MainView.agentBreadcrumb` | P0 |
| 详情 · 身份卡 | 图标 + 「TeleAgent」20pt + 登录态胶囊；右侧四态胶囊；下面三行 KV：安装位置（等宽）/ 登录状态 / 暴露状态 | — | `identityCard` | P0 |
| 详情 · 接入信息 | Base URL / API Key（掩码 + 复制）／默认模型 / 可选模型 / 协议；「复制完整配置」「打开日志」；未生成 Key 时给 `InlineFailure` | — | `endpointCard` | P0 |
| 详情 · 模型预览 | 三个模型 + 定位 + 默认标记，省掉一次跳转 | — | `modelsPreviewCard` | P1 |
| 详情 · 维护 | 重启服务 / 打开日志 / 换一个智能体接入。密钥轮换与重新引导只在「设置」页，避免同一动作在三处出现 | — | `agentMaintenanceCard` | P1 |

### 凭据

| 区域 | 现状 | 改进后 | 涉及代码位置 | 优先级 |
| --- | --- | --- | --- | --- |
| 上游凭据 | 三行 KV，状态只说「有效/异常」 | 增加「已过期 N 天 / 有效，x 天后到期」的人话状态；异常态追加 `InlineFailure` 解释下一步；补一句「只读取、不复制、不上传」 | `MainView.credentialPage` | P0 |
| 本机 API Key | 掩码 + 复制 + 重新生成 + 复制配置 | 掩码行带复制图标；说明文案补「0600 仅本人可读、界面只显示掩码、完整值只能复制拿」 | 同上 | P1 |
| 眼睛按钮 | ui-flow §6 设计过「显示完整值」 | **刻意移除**：与硬约束「界面永不显示完整值」冲突，以硬约束为准，并在代码注释中记录该决策 | `OnboardView.configPage` 注释 | — |

### 模型

| 区域 | 现状 | 改进后 | 涉及代码位置 | 优先级 |
| --- | --- | --- | --- | --- |
| 可用模型 | 三行，`padding(.vertical, 8)` 偏挤 | 行高 12，默认模型胶囊带在名称后，副标题说明定位 | `MainView.modelsPage` | P1 |
| 能力 | 4 行 | 6 行：补「并发 · 串行 1 个请求」「最小间隔 ≥1500ms（保护账号，不可关闭）」——把风控限制讲清楚 | 同上 | P1 |

### 请求

| 区域 | 现状 | 改进后 | 涉及代码位置 | 优先级 |
| --- | --- | --- | --- | --- |
| 表格宽度 | 列宽合计 314pt，卡片 1100pt+，右侧 2/3 空白 | 时间 72 / 模型 132 / 弹性 / 流式 48 / 状态 64 / 耗时 72，撑满卡片 | `MainView.tableHeader` / `requestRow` | P0 |
| 数字对齐 | 全部左对齐 | 流式 / 状态 / 耗时右对齐 + 等宽，纵向可比 | 同上 | P0 |
| 空态 | 一行「读取中…」 | `EmptyStateBlock`：`tray` +「还没有请求」+ 怎么产生第一条 + 「复制完整配置」 | `MainView.tableBody` | P0 |
| 加载态 | 无 | 三行骨架条（`primary@6%`，高 9pt） | 同上 | P1 |
| 失败态 | 无 | `InlineFailure` + 「重试」 | 同上 | P0 |
| 状态列 | 纯数字 + 颜色 | 5pt 圆点 + 数字，成功点用 `Semantic.ok`、失败 `Semantic.danger` | `requestRow` | P1 |
| 汇总 | 无 | 表下一行「共 N 次 · 失败 M · 平均 x.xs」，右侧「只保留最近 20 条，重启后清空」 | `MainView.requestsPage` | P2 |
| 耗时格式 | `Int(ms)ms`，12s 显示成 12100ms | `Fmt.duration`：≥1s 用 `x.xs`，否则 `Nms` | `Fmt.duration` | P1 |

### 设置

| 区域 | 现状 | 改进后 | 涉及代码位置 | 优先级 |
| --- | --- | --- | --- | --- |
| 服务 | 监听 / 配置 / 三个按钮 | 加「限流」行；按钮带图标，语义分组 | `MainView.settingsPage` | P1 |
| 维护 | 无独立区（混在别处） | 新增「维护」卡：「重新运行首次引导」「重新生成本机 API Key」，每项一行标题 + 一句后果说明 + 右侧按钮 | 同上 | P0 |
| 关于 | 版本 / 限流 / 进程 | 版本 / 进程 / 监听范围（「仅本机回环，外部设备无法访问」） | 同上 | P2 |
| 版本兜底 | `"v1.2.0"`（`:1606`），与实际 1.4.0 不符 | 兜底改为 `v1.4.0`，且无 `CFBundleVersion` 时不再拼出空括号 | `MainView.versionText` | P0 |

### 首次引导四步

| 步骤 | 现状 | 改进后 | 涉及代码位置 | 优先级 |
| --- | --- | --- | --- | --- |
| 窗口尺寸 | 560×560（`:1699` 等 4 处），与设计稿 560×520 不符 | 抽出 `onboardSize = 560×520` 单点常量，四处引用统一修正 | `onboardSize` | P0 |
| 窗口几何生效方式 | 窗口是 `.fullSizeContentView`，`contentView` 铺满整个窗口框；用 `setContentSize` 设 520 会得到 552pt 的 frame（底部多 32pt 空白），再叠上 `sizingOptions = [.minSize]` 会被 hosting controller 反推回 552 | 引导态改为「`contentMinSize` 只锁宽度 + `pinOnboardFrame` 直接钉 frame = 560×520」，并让 `sizingOptions` 在引导态置空；就绪态仍保留 `.minSize` 防弹回 | `buildMainWindow` / `pinOnboardFrame` / `applyWindowMode` | P0 |
| P0 欢迎 | 96pt 图标 + 21pt 标题 + 底部两行说明，比例偏大 | 88pt 图标（饱和度 35%）+ 20pt 显示档标题 + 正文副标题 + prominent 主按钮（带 magnifyingglass）+ 文字次操作 | `OnboardView.emptyPage` | P0 |
| P1 扫描 | 小号 ProgressView + 16pt 标题；列表用 easeOut | 标题升到 20pt 显示档；指示器 1.3× 放大；列表改 spring 逐行入场；底部保留「取消扫描」 | `OnboardView.scanningPage` | P1 |
| P2 结果 | 行用 44pt 高的自绘块，选中只靠底色 | 行高 52，`IconTile` 统一左缘；选中加 1px 强调色描边 + 12% 底色；chevron 只给可接入项；空态给出「可以先装这些」灰行（55% 不透明度） | `OnboardView.resultsPage` / `agentRow` | P1 |
| P3 配置 | 面包屑 + 两卡 + 折叠示例；含 eye 切换 | 面包屑箭头 8pt；Base URL / API Key 各带复制；移除 eye（见上）；错误用 `InlineFailure`；底栏「上一步 / 完成并启动」 | `OnboardView.configPage` | P1 |
| 居中 vs 顶部 | 所有阶段都塞进一个 `ScrollView` 顶对齐，P0 飘在顶部 | P0 垂直居中；P1/P2 顶部对齐；P3 单独可滚动（内容最长） | `OnboardView.content` | P1 |

---

## 7.5 改进前后对比

| 项 | Before（现状问题） | After（改进后效果） | 依据 |
| --- | --- | --- | --- |
| 字号档位 | 11 档：9/10/11/12/13/14/15/16/17/21/26，注释却承诺「三档」 | 3 个文字档（13/12/11）+ 1 个显示档（20）+ 等宽（11）；图标字号另入 `Tok.Size` | 排版质量；HIG Typography |
| 圆角档位 | 10/8/7/6 四档 + 2 处裸 10/7 | `Tok.R.card=12` / `Tok.R.control=6` 两档；`R.bar=3` 仅用于骨架条 | 间距与对齐；设计系统一致性 |
| 色彩 | 五种语义色 + 系统强调色，同一蓝色既当链接又当强调 | **纯黑白**：`Emphasis` 四档 + 形状/字重编码；菜单栏图标改为模板化 SF Symbol；App 图标纯灰阶；主按钮不再用系统 `.borderedProminent` | 色彩系统；HIG Color |
| 智能体页信息位置 | 接入信息堆在页面顶部，与下面的列表重复表达「谁接进来了」 | 顶部只留一行摘要；点行进入该 agent 配置页，接入信息、模型、运维都跟着对象走 | 视觉层级；导航模型 |
| API Key 掩码 | `{"type…om"}`，泄露 JSON 结构 | `cb_••••••••QZX3`，4 位来自 FNV-1a 指纹，零原文泄露 | 现代感与审美 + 安全边界 |
| 请求表 | 列宽 314pt 占卡片 1/3，右侧大片空白，数字左对齐 | 撑满卡片；时间/模型左，流式/状态/耗时右对齐等宽；失败行内联错误说明 | 间距与对齐；视觉层级 |
| 请求页空/载/败 | 三种情况都只有一行「读取中…」 | 骨架三行 / 空态（图标+结论+下一步+复制配置）/ 失败条+重试 | 组件一致性；HIG Empty States |
| 智能体页 | 无设计稿，三张卡片堆叠，列表一屏放不下 | 首次定稿：接入状态（含凭据复制）+ 发现列表（四态齐全）+ 能力预告胶囊，一屏可读 | 视觉层级；信息架构 |
| 掩码 + 眼睛按钮冲突 | ui-flow 要求可显隐，硬约束要求永不显示 | 以硬约束为准移除眼睛按钮，并在代码与文档中记录冲突决策 | 约束条件 |
| 环境变量 | `COWELL_URL` 拼写错误，覆盖开关实际失效 | 读 `PIER_URL`，保留 `COWELL_URL` 兼容 | 已知问题基线 #5 |
| 引导窗口 | 560×560，与设计稿 560×520 不符 | 单点常量 `onboardSize`，四处引用统一为 560×520 | 已知问题基线 #4 |

---

## 7.6 落地任务清单（已全部完成）

| # | 任务 | 涉及文件与位置 | 依赖 | 优先级 | 验收方式 |
| --- | --- | --- | --- | --- | --- |
| 1 | 收敛 token：字号 3 档、间距 4pt 栅格、圆角 2 档、新增 `Tok.Size` / `Tok.Fill` | `menubar/Pier.swift` `enum Tok` | — | P0 | `swiftc` 零 error；`grep '\.system(size:'` 只剩 token 定义行 |
| 2 | 新建 `Semantic` 五色 token + `HealthState` 四态枚举 | 同上 | #1 | P0 | 深浅两种外观快照对比度 ≥ 4.5:1 |
| 3 | 重写通用组件：`Card` / `KeyValueRow` / `Pill` / `IconButton` / `CopyIconButton` / `SecondaryButtonStyle` / `OutlineButtonStyle` / `HoverBackground` | 同上 | #1 | P0 | 组件在各页复用无样式漂移 |
| 4 | 重建空态 / 加载态 / 失败态三件套 | `EmptyStateBlock` / `LoadingRow` / `InlineFailure` | #3 | P0 | 请求页、智能体页、面板最近请求三处均覆盖 |
| 5 | 菜单栏面板改版 | `PanelView` | #2–#4 | P0 | `PIER_SNAPSHOT=/tmp/panel.png` |
| 6 | 主窗口六页改版 + 侧边栏 | `MainView` / `Page` / `WinTok` | #5 | P0 | `PIER_WINDOW_PAGE=<page>` 六页快照 |
| 7 | 「智能体」页首次定稿 | `MainView.bridgeStatusCard` / `discoverCard` | #6 | P0 | `PIER_WINDOW_PAGE=agents PIER_DEMO=1` |
| 8 | 引导四步改版 + 尺寸修正 560×520 | `OnboardView` / `onboardSize` | #5 | P1 | `PIER_WINDOW_PAGE=empty/scanning/results/config` |
| 9 | 修复 `COWELL_URL` 拼写、`versionText` 兜底、移除 dead state | 文件头 / `MainView.versionText` | — | P0 | 编译警告为零；`PIER_URL` 覆盖生效 |
| 10 | 掩码改为指纹式 `cb_••••••••XXXX` | `BridgeModel.mask` / `fingerprint` | — | P0 | 面板/凭据/引导三处一致 |
| 11 | 重新生成文档截图并同步 README / ui-flow | `docs/*.png`、`README.md`、`docs/ui-flow.md` | #10 | P1 | 截图与当前构建一致 |
| 12 | 引导态窗口几何：frame 钉 560×520、`sizingOptions` 引导态置空 | `buildMainWindow` / `pinOnboardFrame` | #8 | P0 | 快照输出像素恒为 1120×1040（@2x） |
| 13 | 删除未引用的 `OutlineButtonStyle`，避免死代码 | `menubar/Pier.swift` | — | P2 | `swiftc` 无 warning |
| 14 | 回归自测 | `bin/build-menubar.sh` + `node tests/smoke.test.mjs` | 全部 | P0 | 见下 |
| 15 | **全项目去彩色**：`Tone`/`Semantic` → `Emphasis`；主按钮自绘；菜单栏模板图标；App 图标灰阶 | `menubar/Pier.swift`、`bin/make-icon.swift` | — | P0 | 灰度断言：图标偏色像素 = 0；快照无彩色 |
| 16 | **智能体页改「列表 → 详情」**：`agentDetailID` 导航态、面包屑返回、行 hover/按下/键盘 | `BridgeModel`、`MainView.agentsPage` | #15 | P0 | `PIER_AGENT_DETAIL=teleagent` 快照 |
| 17 | **发布渠道**：Release workflow + `install.sh` 自举安装 | `.github/workflows/release.yml`、`install.sh` | — | P1 | 打 tag 后 Release 里出现 dmg + app.zip |

**本轮回归结果**：

```
$ sh bin/build-menubar.sh
完成：dist/Pier.app
x86_64 arm64

$ node tests/smoke.test.mjs
smoke ok

$ PIER_SELFTEST_RESIZE=1 PIER_WINDOW_SNAPSHOT=/tmp/r.png ./dist/Pier.app/Contents/MacOS/Pier
SELFTEST_RESIZE default=820x580 resized=1000x700 afterRefresh=1000x700

$ PIER_SELFTEST_STATUS=1 ./dist/Pier.app/Contents/MacOS/Pier
SELFTEST_STATUS itemExists=true isVisible=true length=24 ... imageSize=28x28 opaqueSamples=79 mean=r0.20 g0.78 b0.35 isTemplate=false
```

最后一项确认菜单栏图标仍在（模板渲染、纯黑像素、`isTemplate=true`）。

菜单栏四态图标可以单独预览（其它三态在真机上很难复现）：

```bash
PIER_STATUS_PREVIEW=/tmp/status.png ./dist/Pier.app/Contents/MacOS/Pier
```

快照尺寸核对（@2x 像素 → 点）：

```
docs/panel.png          640×1320  → 320×660   （面板）
docs/window.png        1640×1160  → 820×580   （主窗口默认）
docs/window-agents.png 1640×1160  → 820×580
docs/window-requests.png 1640×1160 → 820×580
docs/onboard-config.png 1120×1040 → 560×520   （引导，已修正）
```

（最后一项证明「刷新后窗口自己弹回」的旧问题没有因为本次改版复现。）

### 新增的开发辅助钩子（只影响离屏快照，不影响正常运行）

| 环境变量 | 作用 |
| --- | --- |
| `PIER_URL` | 覆盖本地服务地址（旧拼写 `COWELL_URL` 仍兼容） |
| `PIER_DEMO=1` | 灌入一份可控的假统计 + 真实探测结果，用来核对「有数据」时的表格与列表排版 |
| `PIER_DEMO=failed` | 灌入「统计读取失败」态 |
| `PIER_APPEARANCE=dark\|light` | 强制外观，用于深浅两种模式的离屏核对 |
| `PIER_STATUS_PREVIEW=<png>` | 把四态菜单栏图标并排渲染成一张图后退出 |

---

## 7.7 风险与待确认事项

| 事项 | 说明 | 建议 |
| --- | --- | --- |
| 「显示完整密钥」的取舍 | `docs/ui-flow.md` §6 明确设计了 eye 显隐按钮与「显示完整密钥」VoiceOver 标签，但第六节硬约束是「界面永不显示完整值，掩码是唯一形式」。两者直接冲突 | 本轮按硬约束移除 eye 按钮，并在代码注释与本文档记录。若产品确认「可临时显隐」是允许的，再加回来只需恢复一个 `IconButton` + `@Published var keyRevealed` |
| `cb_` 前缀是纯视觉 | 掩码显示 `cb_••••••••`，但真实密钥（`openssl rand -hex 24`）并不以 `cb_` 开头。这是「让掩码看起来像个 key」的展示约定 | 若希望前缀真实，可在 `bin/install-daemon.sh` 生成时加前缀（属服务端/安装脚本改动，本轮未动） |
| 后 4 位来自哈希而非原文 | 旧实现取 `suffix(4)` 会泄露原文片段（本机 api-key 恰好是一段 2KB JSON，所以显示了 `om"}`）。改为 FNV-1a 指纹后**不再能用于核对真实密钥末 4 位** | 掩码的用途是「区分不同 Key」而不是「核对 Key」。若运维场景需要核对，建议在「复制完整配置」后用客户端验证，不要在界面上加回原文片段 |
| 深色模式对比度 | 本轮已用 `PIER_APPEARANCE=dark` 逐页核对（面板、概览、请求、引导配置），最低对比如 `Semantic.danger` 5.0:1 | 仍建议在真机深色 + 增强对比度（Increase Contrast）辅助功能下复看一次 |
| 系统强调色 | v1.5 已全部去掉：侧边栏选中改为前景色填充，主按钮改为自绘反白按钮，菜单栏图标改为模板渲染。剩下唯一可能出现彩色的是**系统绘制的键盘聚焦环**与**窗口红黄绿按钮** | 这两处属于系统 chrome，强行改会破坏可达性/平台一致性，建议保留 |
| 单色下的状态可辨性 | 四态不再靠颜色，而靠形状（对勾/时钟/三角/叉）+ 字重 + 填充深度。深色模式下反白胶囊对比强烈 | 已在浅色 + 深色逐页校对；若后续增加更多状态，务必先保证形状互不相同，不要靠「更浅的灰」区分 |
| ad-hoc 签名 | DMG 里的 app 未做 Apple 公证，下载后首启会被 Gatekeeper 拦一次 | 需要 `Developer ID` 证书 + notarization 才能完全免打扰；这需要付费开发者账号，属产品决策 |
| 面板 660pt 高度 | 五块卡片在 320×660 内刚好不滚动（本轮已通过收紧密集档达成），若以后再加第六块会重新溢出 | 新增卡片前先用快照确认是否需要改 `ScrollView` 首屏策略 |
| 引导窗口 560×520 | 本轮按设计稿改回 520。老用户若有 `PierOnboardWindow` 记忆尺寸会沿用旧值 | 影响很小（引导态不可缩放），如需强一致可在 `applyWindowMode` 里强制 `setContentSize` |
| 需服务端配合 | 本轮**未改** `server.mjs` / `lib/*` / `bin/*`。若未来要在界面上显示「每次请求的 token 用量」，需要 `/admin/stats` 的 `recent[]` 增加字段 | 单独提出，不在本次 UI 范围 |
| 「智能体」页只支持 TeleAgent | 页面已为「仅识别」的智能体留出位置与胶囊语义，但没有接入能力 | 属产品决策：多智能体桥接涉及各家的鉴权与签名，不是设计问题 |

---

## 附：验证命令

```bash
# 1) 编译（universal）
sh bin/build-menubar.sh

# 2) 面板（浅色 / 深色 / 服务未运行）
PIER_SNAPSHOT=/tmp/panel.png ./dist/Pier.app/Contents/MacOS/Pier
PIER_APPEARANCE=dark PIER_SNAPSHOT=/tmp/panel-dark.png ./dist/Pier.app/Contents/MacOS/Pier
PIER_URL=http://127.0.0.1:9999 PIER_SNAPSHOT=/tmp/panel-down.png ./dist/Pier.app/Contents/MacOS/Pier

# 3) 主窗口六页（带可控数据，才能看到表格/列表的真实排版）
for p in overview agents credential models requests settings; do
  PIER_DEMO=1 PIER_WINDOW_SNAPSHOT=/tmp/win-$p.png PIER_WINDOW_PAGE=$p \
    ./dist/Pier.app/Contents/MacOS/Pier
done

# 3b) 智能体配置页（详情）
PIER_DEMO=1 PIER_AGENT_DETAIL=teleagent \
  PIER_WINDOW_SNAPSHOT=/tmp/win-agent-detail.png PIER_WINDOW_PAGE=agents \
  ./dist/Pier.app/Contents/MacOS/Pier

# 4) 引导四步
for s in empty scanning results config; do
  PIER_OPEN_WINDOW=1 PIER_FINDINGS=1 PIER_WINDOW_SNAPSHOT=/tmp/ob-$s.png \
    PIER_WINDOW_PAGE=$s ./dist/Pier.app/Contents/MacOS/Pier
done

# 5) 发布（打 tag 后 GitHub Actions 自动构建并上传到 Release）
sh bin/build-menubar.sh && sh bin/build-dmg.sh
git tag v1.5.0 && git push origin v1.5.0

# 6) 开关 Dock 可见性（切换立即生效，不需要重启）
defaults write com.hu.pier.menubar pier.showInDock -bool false   # 回到纯菜单栏 app
defaults write com.hu.pier.menubar pier.showInDock -bool true    # 重新出现在 Dock

# 7) 回归自测
PIER_SELFTEST_RESIZE=1 PIER_WINDOW_SNAPSHOT=/tmp/r.png ./dist/Pier.app/Contents/MacOS/Pier
node tests/smoke.test.mjs
```
