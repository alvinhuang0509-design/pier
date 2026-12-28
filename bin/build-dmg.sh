#!/bin/sh
# build-dmg.sh — 把 Pier 打成可分发的 .dmg 安装镜像
#
# 产物：dist/Pier-<版本>.dmg（UDZO 压缩，arm64 + x86_64 通用）
# 用法：sh bin/build-dmg.sh [输出目录]
#
# 镜像里有三样东西：
#   Pier.app        预编译的菜单栏程序（通用二进制，ad-hoc 签名）
#   安装 Pier.command  双击即可装后台服务 + 菜单栏开机自启（推荐）
#   README.txt         两步安装说明与卸载方式
#   应用程序（快捷方式）  只想手动拖 app 时用；注意没有后台服务时圆点会是红色
#
# 为什么不能只放 app：Pier 是「常驻后台的桥接服务 + 状态仪表盘」，
# 菜单栏 app 只是仪表盘。服务本体（server.mjs + launchd）必须由 install.sh 装，
# 否则 app 打开后永远显示「服务未运行」。所以镜像里带上可双击的安装入口。

set -eu

DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$DIR/dist}"
APP="$OUT/Pier.app"

command -v hdiutil >/dev/null || { echo "缺少 hdiutil（macOS 自带，不应缺失）" >&2; exit 1; }

# 避免把旧菜单栏与新版桥接服务打进同一个镜像。
SWIFT_SHA="$(shasum -a 256 "$DIR/menubar/Pier.swift" | cut -d' ' -f1)"
if [ ! -x "$APP/Contents/MacOS/Pier" ] || ! grep -q "$SWIFT_SHA" "$APP/Contents/Resources/build-info.json"; then
  echo "未找到与源码匹配的菜单栏应用，先编译…"
  sh "$DIR/bin/build-menubar.sh" "$OUT"
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null || echo 0.0.0)"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$APP/Contents/Info.plist" 2>/dev/null || echo 0)"
DMG="$OUT/Pier-$VERSION.dmg"

STAGE="$(mktemp -d)"
VOL="$STAGE/Pier"
MOUNT_POINT=""
cleanup() {
  if [ -n "$MOUNT_POINT" ] && [ -d "$MOUNT_POINT" ]; then
    hdiutil detach "$MOUNT_POINT" -quiet -force 2>/dev/null || true
  fi
  rm -rf "$STAGE"
}
trap cleanup EXIT

mkdir -p "$VOL/payload"

# ---------------------------------------------------------------- 菜单栏 app

# ditto 而不是 cp -R：保留资源分支、扩展属性与符号链接，代码签名不会失效
ditto "$APP" "$VOL/Pier.app"

# ---------------------------------------------------------------- 安装载荷

# 只带安装需要的文件（不带 .git / dist / node_modules / 截图），
# 装完由 install.sh 同步到 ~/Library/Application Support/pier。
for item in server.mjs lib bin package.json install.sh README.md LICENSE; do
  [ -e "$DIR/$item" ] && cp -R "$DIR/$item" "$VOL/payload/"
done
# 源码与图标一起带上：新机器若带 swiftc 且想重新编译，install.sh 能直接原地编译
[ -d "$DIR/menubar" ] && cp -R "$DIR/menubar" "$VOL/payload/"
[ -d "$DIR/icon" ] && cp -R "$DIR/icon" "$VOL/payload/"
[ -d "$DIR/tests" ] && cp -R "$DIR/tests" "$VOL/payload/"

# 载荷里的 app 用镜像自带这份（保证和装出来的菜单栏程序是同一版本）
mkdir -p "$VOL/payload/dist"
ditto "$APP" "$VOL/payload/dist/Pier.app"

# ---------------------------------------------------------------- 双击安装入口

cat > "$VOL/安装 Pier.command" <<'COMMANDEOF'
#!/bin/sh
# 双击这个文件就会在「终端」里跑完整安装：
#   1. 把安装载荷复制到临时目录（镜像本身是只读的）
#   2. 调用 install.sh：生成 api-key、装 launchd 服务、装菜单栏程序到 ~/Applications
#   3. 装完提示按回车关闭窗口
set -u
cd "$(dirname "$0")" || exit 1

BOLD="$(printf '\033[1m')"; DIM="$(printf '\033[2m')"; RED="$(printf '\033[31m')"
YELLOW="$(printf '\033[33m')"; RESET="$(printf '\033[0m')"

if [ ! -d payload ]; then
  echo "${RED}✗ 找不到 payload 目录。${RESET}"
  echo "  请确认是从 Pier 安装镜像里运行的，而不是单独拷出来的这个文件。"
  printf '\n按回车关闭…'; read -r _; exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "${BOLD}Pier 安装程序${RESET}"
echo "${DIM}安装到本机：后台服务 + 菜单栏程序（不需要联网下载）${RESET}"
echo
echo "· 正在展开安装文件…"
# ditto 保留可执行权限；cp -R 在部分情况下会丢
ditto payload "$TMP/pier"

if [ ! -f "$TMP/pier/install.sh" ]; then
  echo "${RED}✗ 安装文件不完整（缺少 install.sh）。${RESET}"
  printf '\n按回车关闭…'; read -r _; exit 1
fi
chmod +x "$TMP/pier/install.sh" "$TMP/pier/bin/"*.sh 2>/dev/null || true

echo "· 开始安装（可能会要求输入登录密码 / 钥匙串授权）"
echo
# install.sh 内部会 set -eu，这里不能让它把整个窗口直接关掉
if sh "$TMP/pier/install.sh"; then
  echo
  echo "${BOLD}✓ 安装完成${RESET}"
  echo
  echo "菜单栏顶部现在应该出现一个${BOLD}黑白铃铛图标${RESET}。"
  echo "  · 左键点图标  → 打开状态面板（Base URL / API Key / 最近请求）"
  echo "  · 右键点图标  → 打开主窗口、复制 Base URL、退出"
  echo
  echo "${DIM}如果菜单栏图标变成「叉」：说明后台服务没起来，执行下面这行看日志：${RESET}"
  echo "  tail -n 40 ~/Library/Logs/Pier/pier-*.err.log"
else
  echo
  echo "${YELLOW}! 安装没有走完，上面有具体报错。${RESET}"
  echo
  echo "常见原因："
  echo "  · 没装 Node.js（需要 >= 22）"
  echo
  echo "修好之后可以重新双击本安装程序，或在仓库目录里跑 sh install.sh。"
fi
echo
printf '按回车关闭这个窗口…'
read -r _
COMMANDEOF
chmod +x "$VOL/安装 Pier.command"
# Finder 里让它显示成可双击的终端脚本图标，而不是纯文本
SetFile -t TEXT -c 'ttxt' "$VOL/安装 Pier.command" 2>/dev/null || true

# ---------------------------------------------------------------- 说明文件

cat > "$VOL/README.txt" <<'READMEEOF'
Pier — TeleAgent、WorkBuddy 和 ChatGPT 的本机桥接服务
=========================================================

推荐：双击「安装 Pier.command」

  它会装两样东西：
    · 后台桥接服务（按需启动，分别使用 8642、8643、8644 端口）
    · 菜单栏程序（复制到 ~/Applications，并设为登录自启）

  装完菜单栏会出现一个黑白铃铛图标。左键展开面板，右键是精简菜单。


只想手动拖 app？

  把 Pier.app 拖到「应用程序」文件夹也能装，但这时后台服务还没装，
  菜单栏图标会变成「叉」（服务未运行），面板里没有可用的 Base URL。
  完整功能仍需要跑一次安装程序或 sh install.sh。


第一次打开被系统拦下（「无法验证开发者」）

  本 app 用 ad-hoc 签名，没有做 Apple 公证，这是开源工具的正常状态。
    · 右键点 Pier.app → 打开 → 再点「打开」；或
    · 系统设置 → 隐私与安全性 → 仍要打开


卸载

  1. 菜单栏图标右键 → 退出 Pier
  2. 从「应用程序」删掉 Pier.app
  3. 在任意目录执行（清理 launchd 服务）：
       ~/Library/Application\ Support/pier/install.sh --remove


  配置与密钥保留在 ~/.config/pier，需要彻底清理时手动删除。


安全边界

  · 密钥只写剪贴板，界面永远只显示掩码
  · 在智能体中选择 ChatGPT，点击「启动」。需要时按提示安装 Codex 并登录 ChatGPT。
  · 使用账号的 Codex 额度。客户端只需 Pier 自动生成的本机密钥。
  · 服务只监听 127.0.0.1 回环地址
  · 内置「串行 + ≥1500ms 间隔」限流，保护账号不被风控


项目说明与设计文档见仓库 README.md 与 docs/。
READMEEOF

# 指向 /Applications 的快捷方式，用户拖拽即可安装
ln -s /Applications "$VOL/应用程序"

# 磁盘镜像图标（Finder 挂载后显示 Pier 图标）
if [ -f "$DIR/icon/AppIcon.icns" ]; then
  cp "$DIR/icon/AppIcon.icns" "$VOL/.VolumeIcon.icns"
fi

# ---------------------------------------------------------------- 生成 DMG

rm -f "$DMG"
echo "打包 Pier $VERSION ($BUILD) → $DMG"

# 两步生成：先做可读写镜像，把「自定义图标」标志写到卷根，再压成只读。
# 直接 -format UDZO 打出来的卷没有 C 标志，Finder 会忽略 .VolumeIcon.icns。
RW_DMG="$STAGE/rw.dmg"
hdiutil create \
  -volname "Pier" \
  -srcfolder "$VOL" \
  -fs HFS+ \
  -format UDRW \
  -quiet \
  "$RW_DMG"

RW_MOUNT="$STAGE/rw-mount"
mkdir -p "$RW_MOUNT"
MOUNT_POINT="$RW_MOUNT"
hdiutil attach "$RW_DMG" -mountpoint "$RW_MOUNT" -nobrowse -quiet

# 卷根打上自定义图标标志，Finder 才会用 .VolumeIcon.icns
SetFile -a C "$RW_MOUNT" 2>/dev/null || true
# 同时把挂载后的窗口布置成「图标视图」：左边 app，右边应用程序快捷方式
if [ -d "$RW_MOUNT" ] && [ -f "$RW_MOUNT/.VolumeIcon.icns" ]; then
  SetFile -a V "$RW_MOUNT/.VolumeIcon.icns" 2>/dev/null || true
fi

hdiutil detach "$RW_MOUNT" -quiet -force
MOUNT_POINT=""

# UDZO = 压缩只读，体积小、双击即可挂载
hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -o "$DMG" -quiet
rm -f "$RW_DMG"

# ---------------------------------------------------------------- 挂载校验

VERIFY_DIR="$(mktemp -d)"
MOUNT_POINT="$VERIFY_DIR"
hdiutil attach "$DMG" -mountpoint "$VERIFY_DIR" -nobrowse -quiet -readonly

ok=1
[ -x "$VERIFY_DIR/Pier.app/Contents/MacOS/Pier" ] || { echo "✗ 镜像里找不到 Pier.app 可执行文件" >&2; ok=0; }
[ -x "$VERIFY_DIR/安装 Pier.command" ]              || { echo "✗ 镜像里找不到安装程序" >&2; ok=0; }
[ -f "$VERIFY_DIR/payload/install.sh" ]                || { echo "✗ 镜像里缺少安装载荷" >&2; ok=0; }
[ -f "$VERIFY_DIR/payload/server.mjs" ]                || { echo "✗ 镜像里缺少 server.mjs" >&2; ok=0; }
[ -d "$VERIFY_DIR/payload/lib" ]                       || { echo "✗ 镜像里缺少 lib/" >&2; ok=0; }

[ -f "$VERIFY_DIR/payload/lib/codex-wire.mjs" ] || { echo "✗ 镜像里缺少 ChatGPT 账号适配器" >&2; ok=0; }
[ -f "$VERIFY_DIR/payload/lib/chatgpt-wire.mjs" ] || { echo "✗ 镜像里缺少 ChatGPT 适配器" >&2; ok=0; }

if ! codesign --verify --deep --strict "$VERIFY_DIR/Pier.app" 2>/dev/null; then
  echo "⚠️  警告：镜像内 app 的代码签名校验未通过（ad-hoc 签名在部分系统上会这样）" >&2
fi

MOUNTED_VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' \
  "$VERIFY_DIR/Pier.app/Contents/Info.plist" 2>/dev/null || echo "?")"
ARCHS="$(lipo -archs "$VERIFY_DIR/Pier.app/Contents/MacOS/Pier" 2>/dev/null || echo "?")"

hdiutil detach "$VERIFY_DIR" -quiet -force
MOUNT_POINT=""
rm -rf "$VERIFY_DIR"

[ "$ok" -eq 1 ] || { echo "✗ 镜像校验失败" >&2; exit 1; }

SIZE="$(du -h "$DMG" | awk '{print $1}')"
echo "完成：$DMG"
echo "  版本 $MOUNTED_VERSION · 架构 $ARCHS · 体积 $SIZE"
echo "  内含：Pier.app / 安装 Pier.command / README.txt / payload/"
