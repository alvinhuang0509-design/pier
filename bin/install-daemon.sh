#!/bin/sh
# install-daemon.sh — 一条命令把这套东西装到当前这台 Mac（可反复执行，用于升级）。
#
# 做的事：
#   1. 预检：node、TeleAgent.app 登录状态、主密钥、swiftc
#   2. 生成/复用 api-key、记录 node 路径到 ~/.config/cowbell/
#   3. 同步代码到 ~/Library/Application Support/cowbell（避开 TCC 限制）
#   4. 装 launchd 常驻服务 com.hu.cowbell（KeepAlive）
#   5. 编译并安装菜单栏小程序到 ~/Applications，设为登录自启
#
# 用法：
#   sh bin/install-daemon.sh              # 安装 / 升级
#   sh bin/install-daemon.sh --status     # 看两个服务的状态
#   sh bin/install-daemon.sh --remove     # 卸载两个 LaunchAgent（保留配置和副本）
#   sh bin/install-daemon.sh --no-menubar # 只装后台服务，不装菜单栏
set -eu

SRC="$(cd "$(dirname "$0")/.." && pwd)"
CONF="$HOME/.config/cowbell"
DEST="$HOME/Library/Application Support/cowbell"
AGENTS="$HOME/Library/LaunchAgents"
LABEL="com.hu.cowbell"
MENU_LABEL="com.hu.cowbell-menubar"
MENU_APP="$HOME/Applications/Cowbell.app"
DOMAIN="gui/$(id -u)"
PLIST="$AGENTS/$LABEL.plist"
MENU_PLIST="$AGENTS/$MENU_LABEL.plist"
PORT=8642

fail() { echo "✗ $1" >&2; exit 1; }
warn() { echo "! $1" >&2; }

# ---------- 只读命令 ----------

case "${1:-}" in
  --status)
    for L in "$LABEL" "$MENU_LABEL"; do
      printf '=== %s ===\n' "$L"
      launchctl print "$DOMAIN/$L" 2>/dev/null | sed -n '1,8p' || echo "未安装"
    done
    echo "--- healthz ---"
    curl -s --max-time 3 "http://127.0.0.1:$PORT/healthz" || echo "(未响应)"
    echo
    exit 0
    ;;
  --remove)
    for L in "$LABEL" "$MENU_LABEL"; do
      launchctl bootout "$DOMAIN/$L" 2>/dev/null || true
    done
    rm -f "$PLIST" "$MENU_PLIST"
    echo "已卸载两个 LaunchAgent。"
    echo "保留：${DEST}（运行副本）、${CONF}（配置）、${MENU_APP}（菜单栏程序）"
    exit 0
    ;;
esac

NO_MENUBAR=0
[ "${1:-}" = "--no-menubar" ] && NO_MENUBAR=1

# ---------- 预检 ----------

echo "== 预检 =="

NODE="$(command -v node || true)"
if [ -z "$NODE" ] || [ ! -x "$NODE" ]; then
  fail "没有 node。先装 Node（例如 brew install node），或设置 TELEAGENT_NODE 指向 node 后重试。"
fi
echo "node: $NODE ($("$NODE" -v))"

TOKENS="$(ls "$HOME/.local/share/TeleAgent/users/"*/app-auth/token.json 2>/dev/null || true)"
if [ -z "$TOKENS" ]; then
  fail "没找到 TeleAgent 登录信息。请先安装并登录 TeleAgent.app，登录后重试（期望路径：~/.local/share/TeleAgent/users/*/app-auth/token.json）"
fi
echo "TeleAgent 凭据: $(printf '%s\n' "$TOKENS" | wc -l | tr -d ' ') 个账号"

if [ ! -f "$CONF/safe-storage.key" ]; then
  warn "还没有主密钥文件（$CONF/safe-storage.key）"
  echo "  需要从登录钥匙串一次性导出，之后就不再依赖钥匙串。"
  if [ -r /dev/tty ] || { [ -t 0 ] && [ -t 1 ]; }; then
    printf "  现在导出？会弹一次钥匙串授权 [Y/n] "
    if [ -r /dev/tty ]; then
      read -r ans < /dev/tty || ans=y
    else
      read -r ans || ans=y
    fi
    case "${ans:-y}" in
      [Yy]*|"")
        mkdir -p "$CONF" && chmod 700 "$CONF"
        "$NODE" "$SRC/bin/import-safe-storage-key.mjs" || fail "导出失败。可手动重试：node $SRC/bin/import-safe-storage-key.mjs"
        ;;
      *)
        fail "已取消。没有主密钥时后台服务解不开 token，装上也用不了。"
        ;;
    esac
  else
    fail "非交互环境。请先在终端手动执行：node $SRC/bin/import-safe-storage-key.mjs"
  fi
fi
echo "主密钥: 已就绪"

mkdir -p "$CONF"
chmod 700 "$CONF"

if [ -s "$CONF/api-key" ]; then
  echo "api-key: 复用已有的"
else
  printf '%s' "$(openssl rand -hex 24)" > "$CONF/api-key"
  chmod 600 "$CONF/api-key"
  echo "api-key: 已生成新的随机密钥"
fi

printf '%s' "$NODE" > "$CONF/node-path"
chmod 600 "$CONF/node-path"

if [ -s "$CONF/install-id" ]; then
  echo "install-id: 复用 $(cat "$CONF/install-id")"
else
  UUID="$(uuidgen | tr 'A-Z' 'a-z')"
  printf '%s' "$UUID" > "$CONF/install-id"
  chmod 600 "$CONF/install-id"
  echo "install-id: 新生成 ${UUID}（每台机器必须不同）"
fi

# ---------- 同步代码 ----------

echo
echo "== 同步代码 → $DEST =="
mkdir -p "$DEST" "$AGENTS"
rsync -a --delete --exclude node_modules --exclude dist --exclude .git "$SRC"/ "$DEST"/
chmod 700 "$DEST/bin/launch.sh" "$DEST/bin/build-menubar.sh" "$DEST/bin/import-safe-storage-key.mjs" 2>/dev/null || true

# ---------- 装后台服务 ----------

echo
echo "== 安装 launchd 常驻服务（${LABEL}）=="
cat > "$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/sh</string>
    <string>$DEST/bin/launch.sh</string>
  </array>
  <key>RunAtLoad</key><true/>
  <!-- 只在异常退出后拉起：正常「退出 Cowbell」不该被 launchd 立刻重启 -->
  <key>KeepAlive</key>
  <dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>StandardOutPath</key><string>/tmp/cowbell.out.log</string>
  <key>StandardErrorPath</key><string>/tmp/cowbell.err.log</string>
</dict></plist>
PLISTEOF
chmod 644 "$PLIST"

boot() {  # $1=label $2=plist —— launchd 刚 bootout 完偶发 EIO，重试几次
  L="$1"; P="$2"; n=1
  launchctl bootout "$DOMAIN/$L" 2>/dev/null || true
  while launchctl print "$DOMAIN/$L" >/dev/null 2>&1; do
    sleep 1; n=$((n+1)); [ "$n" -gt 10 ] && break
  done
  n=1
  until launchctl bootstrap "$DOMAIN" "$P" 2>/dev/null; do
    n=$((n+1))
    if [ "$n" -gt 5 ]; then echo "✗ 无法加载 ${L}（launchctl bootstrap 连续失败）" >&2; return 1; fi
    sleep 2
  done
}
boot "$LABEL" "$PLIST"
sleep 2

# ---------- 装菜单栏小程序 ----------

if [ "$NO_MENUBAR" -eq 0 ]; then
  echo
  echo "== 菜单栏程序 =="
  APP_SRC="$SRC/dist/Cowbell.app"
  APP_BIN="$APP_SRC/Contents/MacOS/Cowbell"
  # 仓库自带预编译通用二进制：新机器没有 Command Line Tools 也能直接装。
  # 是否过期看 build-info.json 里记录的源码指纹（git clone 会把 mtime 全刷成当前时间，不可靠）。
  NEED_BUILD=1
  if [ -x "$APP_BIN" ]; then
    SWIFT_SHA="$(shasum -a 256 "$SRC/menubar/Cowbell.swift" | cut -d' ' -f1)"
    BUILT_SHA="$("$NODE" -e 'try{process.stdout.write(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).swift_sha256||"")}catch{}' "$APP_SRC/Contents/Resources/build-info.json" 2>/dev/null || true)"
    if [ "$SWIFT_SHA" = "$BUILT_SHA" ]; then
      NEED_BUILD=0
      echo "使用仓库内置的菜单栏程序（无需编译）"
    elif command -v swiftc >/dev/null; then
      echo "菜单栏源码有更新，重新编译…"
    else
      warn "菜单栏程序与源码不一致，且本机没有 swiftc，仍使用预编译版本"
      NEED_BUILD=0
    fi
  fi
  if [ "$NEED_BUILD" -eq 1 ] && command -v swiftc >/dev/null; then
    sh "$SRC/bin/build-menubar.sh" "$SRC/dist" >/dev/null && echo "已重新编译菜单栏程序"
  fi
  if [ -x "$APP_BIN" ]; then
      mkdir -p "$HOME/Applications"
      rm -rf "$MENU_APP"
      cp -R "$APP_SRC" "$MENU_APP"
      xattr -dr com.apple.quarantine "$MENU_APP" 2>/dev/null || true
      codesign --force -s - "$MENU_APP" >/dev/null 2>&1 || true

      cat > "$MENU_PLIST" <<MENUEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$MENU_LABEL</string>
  <key>ProgramArguments</key>
  <array><string>$MENU_APP/Contents/MacOS/Cowbell</string></array>
  <key>RunAtLoad</key><true/>
  <!-- 只在异常退出后拉起：正常「退出 Cowbell」不该被 launchd 立刻重启 -->
  <key>KeepAlive</key>
  <dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>10</integer>
</dict></plist>
MENUEOF
      chmod 644 "$MENU_PLIST"
      # 关掉可能由 open 手动启动的实例，避免菜单栏出现两个图标
      pkill -f "$MENU_APP/Contents/MacOS/Cowbell" 2>/dev/null || true
      sleep 1
      boot "$MENU_LABEL" "$MENU_PLIST"
      echo "菜单栏: ${MENU_APP}（已设为登录自启）"
  else
    warn "没有可用的菜单栏程序（仓库里缺 dist/，本机也没有 swiftc）。跳过；装命令行工具后重跑：xcode-select --install"
  fi
fi

# ---------- 验证 ----------

echo
echo "== 验证 =="
launchctl list | grep -E "$LABEL" || warn "launchctl 未列出，见 /tmp/cowbell.err.log"
echo "--- healthz ---"
ok=0
for _ in 1 2 3 4 5; do
  H="$(curl -s --max-time 2 "http://127.0.0.1:$PORT/healthz" || true)"
  if [ -n "$H" ]; then
    printf '%s\n' "$H"
    ok=1
    break
  fi
  sleep 1
done
[ "$ok" -eq 1 ] || warn "healthz 没响应。看日志：tail -30 /tmp/cowbell.err.log"

echo
echo "完成。Base URL: http://127.0.0.1:$PORT/v1   模型: chat-pro / chat-lite / chat-nano"
echo "API Key 在 $CONF/api-key（也可点菜单栏「复制 API Key」）。"
