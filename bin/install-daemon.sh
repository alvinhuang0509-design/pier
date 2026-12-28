#!/bin/sh
# install-daemon.sh — 一条命令把这套东西装到当前这台 Mac（可反复执行，用于升级）。
#
# 做的事：
#   1. 预检：node、TeleAgent.app 登录状态、主密钥、swiftc
#   2. 生成/复用 api-key、记录 node 路径到 ~/.config/pier/
#   3. 同步代码到 ~/Library/Application Support/pier（避开 TCC 限制）
#   4. 为每个已桥接智能体装一个独立的 launchd 常驻服务（KeepAlive）：
#        com.hu.pier.teleagent  :8642
#        com.hu.pier.workbuddy  :8643
#        com.hu.pier.chatgpt    :8644
#   5. 编译并安装菜单栏小程序到 ~/Applications，设为登录自启
#
# 用法：
#   sh bin/install-daemon.sh              # 安装 / 升级
#   sh bin/install-daemon.sh --status     # 查看各服务的状态
#   sh bin/install-daemon.sh --remove     # 卸载所有 LaunchAgent（保留配置和副本）
#   sh bin/install-daemon.sh --no-menubar # 只装后台服务，不装菜单栏
set -eu

SRC="$(cd "$(dirname "$0")/.." && pwd)"
CONF="$HOME/.config/pier"
DEST="$HOME/Library/Application Support/pier"
AGENTS="$HOME/Library/LaunchAgents"
# 日志放 ~/Library/Logs/Pier（重启、/tmp 清理都不丢）
LOGS="$HOME/Library/Logs/Pier"
# 每个智能体一个独立服务：独立 label、独立端口、独立 plist。
TELE_LABEL="com.hu.pier.teleagent"
TELE_PORT=8642
TELE_PLIST="$AGENTS/$TELE_LABEL.plist"
WB_LABEL="com.hu.pier.workbuddy"
WB_PORT=8643
WB_PLIST="$AGENTS/$WB_LABEL.plist"
GPT_LABEL="com.hu.pier.chatgpt"
GPT_PORT=8644
GPT_PLIST="$AGENTS/$GPT_LABEL.plist"
MENU_LABEL="com.hu.pier-menubar"
MENU_APP="$HOME/Applications/Pier.app"
DOMAIN="gui/$(id -u)"
MENU_PLIST="$AGENTS/$MENU_LABEL.plist"
# 兼容旧版单一服务，安装时清理掉
LEGACY_LABEL="com.hu.pier"
LEGACY_PLIST="$AGENTS/$LEGACY_LABEL.plist"

fail() { echo "✗ $1" >&2; exit 1; }
warn() { echo "! $1" >&2; }

# ---------- 只读命令 ----------

case "${1:-}" in
  --status)
    for L in "$TELE_LABEL" "$WB_LABEL" "$GPT_LABEL" "$MENU_LABEL"; do
      printf '=== %s ===\n' "$L"
      launchctl print "$DOMAIN/$L" 2>/dev/null | sed -n '1,8p' || echo "未安装"
    done
    echo "--- teleagent :$TELE_PORT ---"
    curl -s --max-time 3 "http://127.0.0.1:$TELE_PORT/healthz" || echo "(未响应)"
    echo
    echo "--- workbuddy :$WB_PORT ---"
    curl -s --max-time 3 "http://127.0.0.1:$WB_PORT/healthz" || echo "(未响应)"
    echo
    echo "--- chatgpt :$GPT_PORT ---"
    curl -s --max-time 3 "http://127.0.0.1:$GPT_PORT/healthz" || echo "(未响应)"
    echo
    exit 0
    ;;
  --remove)
    for L in "$TELE_LABEL" "$WB_LABEL" "$GPT_LABEL" "$MENU_LABEL"; do
      launchctl bootout "$DOMAIN/$L" 2>/dev/null || true
    done
    rm -f "$TELE_PLIST" "$WB_PLIST" "$GPT_PLIST" "$MENU_PLIST"
    echo "已卸载桥接与菜单栏 LaunchAgent。"
    echo "保留：${DEST}（运行副本）、${CONF}（配置）、${MENU_APP}（菜单栏程序）"
    exit 0
    ;;
esac

NO_MENUBAR=0
[ "${1:-}" = "--no-menubar" ] && NO_MENUBAR=1

# ---------- 从旧名（Cowbell / Cairn）迁移 ----------

# 改名后旧安装会留下来：旧的 launchd 启动项仍在跑、配置在 ~/.config/cowbell、
# 菜单栏 app 在 ~/Applications/Cowbell.app。这里一次性清理并搬运，避免出现
# 两个服务抢同一个 8642 端口，或者用户的新 app 读不到旧密钥。
migrate_legacy() {
  OLD_CONF="$HOME/.config/cowbell"
  OLD_DEST="$HOME/Library/Application Support/cowbell"
  OLD_APP="$HOME/Applications/Cowbell.app"

  for L in com.hu.cowbell com.hu.cowbell-menubar; do
    if launchctl print "$DOMAIN/$L" >/dev/null 2>&1; then
      launchctl bootout "$DOMAIN/$L" 2>/dev/null || true
      echo "已停止旧服务 $L"
    fi
    rm -f "$AGENTS/$L.plist"
  done

  if [ -d "$OLD_CONF" ] && [ ! -d "$CONF" ]; then
    mv "$OLD_CONF" "$CONF"
    echo "配置已迁移：~/.config/cowbell → ~/.config/pier"
  fi

  if [ -d "$OLD_APP" ]; then
    rm -rf "$OLD_APP"
    echo "已移除旧的 ~/Applications/Cowbell.app"
  fi

  if [ -d "$OLD_DEST" ]; then
    rm -rf "$OLD_DEST"
    echo "已移除旧的运行副本 Application Support/cowbell"
  fi
}
migrate_legacy

# 从上一版名字 Cairn 迁移：停止旧 launchd 服务、搬运配置与日志、移除旧 app / 运行副本。
migrate_from_cairn() {
  OLD_CONF="$HOME/.config/cairn"
  OLD_LOGS="$HOME/Library/Logs/Cairn"
  OLD_APP="$HOME/Applications/Cairn.app"
  OLD_DEST="$HOME/Library/Application Support/cairn"

  # 旧服务 label 可能包含多个 provider，逐个枚举并卸载
  for L in com.hu.cairn com.hu.cairn-menubar com.hu.cairn.teleagent \
           com.hu.cairn.workbuddy com.hu.cairn.chatgpt com.hu.cairn.codex; do
    if launchctl print "$DOMAIN/$L" >/dev/null 2>&1; then
      launchctl bootout "$DOMAIN/$L" 2>/dev/null || true
      echo "已停止旧服务 $L"
    fi
    rm -f "$AGENTS/$L.plist"
  done

  if [ -d "$OLD_CONF" ] && [ ! -d "$CONF" ]; then
    mv "$OLD_CONF" "$CONF"
    echo "配置已迁移：~/.config/cairn → ~/.config/pier"
  fi
  if [ -d "$OLD_LOGS" ]; then
    # 把 cairn-*.log 改名为 pier-*.log 后搬进来，历史日志能接着读
    for f in "$OLD_LOGS"/cairn*.log; do
      [ -f "$f" ] || continue
      base="$(basename "$f")"
      mv "$f" "$LOGS/${base/cairn/pier}" 2>/dev/null || true
    done
    rmdir "$OLD_LOGS" 2>/dev/null || true
    echo "日志已迁移：~/Library/Logs/Cairn → ~/Library/Logs/Pier"
  fi
  if [ -d "$OLD_APP" ]; then
    rm -rf "$OLD_APP"
    echo "已移除旧的 ~/Applications/Cairn.app"
  fi
  if [ -d "$OLD_DEST" ]; then
    rm -rf "$OLD_DEST"
    echo "已移除旧的运行副本 Application Support/cairn"
  fi
}
migrate_from_cairn

# ---------- 预检 ----------

echo "== 预检 =="

NODE="$(command -v node || true)"
if [ -z "$NODE" ] || [ ! -x "$NODE" ]; then
  fail "没有 node。先装 Node（例如 brew install node），或设置 TELEAGENT_NODE 指向 node 后重试。"
fi
echo "node: $NODE ($("$NODE" -v))"

TOKENS="$(ls "$HOME/.local/share/TeleAgent/users/"*/app-auth/token.json 2>/dev/null || true)"
# 单独使用 ChatGPT / WorkBuddy 不依赖 TeleAgent，也无需授权访问其钥匙串。
INSTALL_TELE=0
if [ -n "$TOKENS" ] && [ -f "$CONF/safe-storage.key" ]; then
  INSTALL_TELE=1
elif [ -n "$TOKENS" ]; then
  warn "TeleAgent 尚未配置主密钥，本次跳过。其他服务可独立安装。"
elif [ -f "$TELE_PLIST" ]; then
  warn "未发现 TeleAgent 登录信息，保留原有服务配置。"
fi

mkdir -p "$CONF"
chmod 700 "$CONF"

# 校验既有 api-key：必须是一行 16–128 字符、不含 JSON 结构字符的本机密钥。
# 历史上有版本把上游 OAuth JSON（以 `{` 开头、2000+ 字节）误写进这个文件，
# 那种内容当 Bearer 一定 401，而且用户复制出来是一整段 JSON，很难自查。
api_key_valid() {
  [ -s "$CONF/api-key" ] || return 1
  KEY="$(tr -d '\r\n' < "$CONF/api-key")"
  case "$KEY" in
    *"{"*|*"}"*|*'"'*|*":"*|*" "*) return 1 ;;
  esac
  LEN=$(printf '%s' "$KEY" | wc -c | tr -d ' ')
  [ "$LEN" -ge 16 ] && [ "$LEN" -le 128 ]
}

if api_key_valid; then
  echo "api-key: 复用已有的"
else
  if [ -s "$CONF/api-key" ]; then
    ERRBAK="$CONF/api-key.invalid.$(date +%s)"
    cp "$CONF/api-key" "$ERRBAK"
    echo "api-key: 原内容不是有效密钥，已备份到 $(basename "$ERRBAK") 并重新生成"
  fi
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
echo "== 安装 launchd 常驻服务 =="
mkdir -p "$LOGS"
chmod 755 "$LOGS"
# 旧版日志在 /tmp（会被系统清理）：挪过来，重启后还能看到历史
for old in /tmp/pier.out.log /tmp/pier.err.log /tmp/pier-teleagent.out.log /tmp/pier-teleagent.err.log /tmp/pier-workbuddy.out.log /tmp/pier-workbuddy.err.log; do
  [ "${PIER_TEST_SKIP_LOG_MIGRATION:-}" != 1 ] || break
  [ -f "$old" ] || continue
  new="$LOGS/$(basename "$old")"
  if [ ! -s "$new" ]; then
    mv "$old" "$new" 2>/dev/null || cp "$old" "$new" 2>/dev/null || true
  else
    rm -f "$old" 2>/dev/null || true
  fi
done

# 生成一个智能体服务的 plist：$1=plist路径 $2=label $3=provider $4=port
write_agent_plist() {
  PL="$1"; LBL="$2"; PROVIDER="$3"; PORT="$4"
  cat > "$PL" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LBL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/sh</string>
    <string>$DEST/bin/launch.sh</string>
    <string>$PROVIDER</string>
    <string>$PORT</string>
  </array>
  <!-- 不随安装/登录自动启动；由用户在应用里点「启动」时才 kickstart -->
  <key>RunAtLoad</key><false/>
  <!-- 运行中被异常杀掉才拉起；正常停止由 UI 触发 bootout，不会被立刻重启 -->
  <key>KeepAlive</key>
  <dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>StandardOutPath</key><string>$LOGS/pier-$PROVIDER.out.log</string>
  <key>StandardErrorPath</key><string>$LOGS/pier-$PROVIDER.err.log</string>
</dict></plist>
PLISTEOF
}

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

# 清掉旧版单一服务（它占着 8642，会和 teleagent 服务冲突）
if launchctl print "$DOMAIN/$LEGACY_LABEL" >/dev/null 2>&1; then
  launchctl bootout "$DOMAIN/$LEGACY_LABEL" 2>/dev/null || true
  echo "已停止旧版单一服务 $LEGACY_LABEL"
fi
rm -f "$LEGACY_PLIST"

# 只有本机确实装了对应智能体才装它的服务
install_agent_service() {
  LBL="$1"; PROVIDER="$2"; PORT="$3"; PLIST="$4"; NAME="$5"
  write_agent_plist "$PLIST" "$LBL" "$PROVIDER" "$PORT"
  chmod 644 "$PLIST"
  # 服务默认不启动。三种情况：
  #   1) 用户手动停过（有 stopped 标记）→ 保持停止
  #   2) 升级时它本来就在跑 → 重启一次以加载新代码
  #   3) 其他（全新安装）→ 只写 plist，不拉起
  if [ -f "$CONF/stopped/$PROVIDER" ]; then
    launchctl bootout "$DOMAIN/$LBL" 2>/dev/null || true
    launchctl disable "$DOMAIN/$LBL" 2>/dev/null || true
    echo "  ${NAME}: 已安装，保持停止（你手动停过；点「启动」恢复）"
    return 0
  fi
  if launchctl print "$DOMAIN/$LBL" 2>/dev/null | grep -q 'state = running'; then
    if launchctl kickstart -k "$DOMAIN/$LBL" 2>/dev/null; then
      echo "  ${NAME}: 已请求重启，稍后验证端口 $PORT"
    else
      warn "${NAME}: 重启失败，请检查服务日志。"
    fi
  else
    echo "  ${NAME}: 已安装 ${LBL}（默认不启动；在应用里点「启动」）"
  fi
}

if [ "$INSTALL_TELE" -eq 1 ]; then
  install_agent_service "$TELE_LABEL" "teleagent" "$TELE_PORT" "$TELE_PLIST" "TeleAgent"
fi
# ChatGPT 可独立安装，启动时通过官方 Codex 检查登录。
install_agent_service "$GPT_LABEL" "chatgpt" "$GPT_PORT" "$GPT_PLIST" "ChatGPT"

if [ -d "/Applications/WorkBuddy.app" ] || [ -d "$HOME/Applications/WorkBuddy.app" ] || [ -d "$HOME/.dsh/workbuddy-vault" ]; then
  install_agent_service "$WB_LABEL" "workbuddy" "$WB_PORT" "$WB_PLIST" "WorkBuddy"
else
  echo "  WorkBuddy: 本机未安装，跳过（装好后重跑安装脚本即可）"
fi

# 迁移旧的 provider 文件：现在每个 agent 独立，不再需要
rm -f "$CONF/provider"
sleep 2

# ---------- 装菜单栏小程序 ----------

if [ "$NO_MENUBAR" -eq 0 ]; then
  echo
  echo "== 菜单栏程序 =="
  APP_SRC="$SRC/dist/Pier.app"
  APP_BIN="$APP_SRC/Contents/MacOS/Pier"
  # 仓库自带预编译通用二进制：新机器没有 Command Line Tools 也能直接装。
  # 是否过期看 build-info.json 里记录的源码指纹（git clone 会把 mtime 全刷成当前时间，不可靠）。
  NEED_BUILD=1
  if [ -x "$APP_BIN" ]; then
    SWIFT_SHA="$(shasum -a 256 "$SRC/menubar/Pier.swift" | cut -d' ' -f1)"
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
  <array><string>$MENU_APP/Contents/MacOS/Pier</string></array>
  <key>RunAtLoad</key><true/>
  <!-- 只在异常退出后拉起：正常「退出 Pier」不该被 launchd 立刻重启 -->
  <key>KeepAlive</key>
  <dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>10</integer>
</dict></plist>
MENUEOF
      chmod 644 "$MENU_PLIST"
      # 关掉可能由 open 手动启动的实例，避免菜单栏出现两个图标
      pkill -f "$MENU_APP/Contents/MacOS/Pier" 2>/dev/null || true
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
launchctl list | grep -E "com\.hu\.pier" || warn "launchctl 未列出任何服务，见 $LOGS/pier-*.err.log"

check_port() {
  P="$1"; NAME="$2"; ok=0
  for _ in 1 2 3 4 5; do
    H="$(curl -s --max-time 2 "http://127.0.0.1:$P/healthz" || true)"
    if [ -n "$H" ]; then
      printf '  %-10s :%s  %s\n' "$NAME" "$P" "$H"
      ok=1
      break
    fi
    sleep 1
  done
  [ "$ok" -eq 1 ] || warn "$NAME :$P 没有响应（日志 $LOGS/pier-*.err.log）"
}

if launchctl print "$DOMAIN/$TELE_LABEL" >/dev/null 2>&1; then
  check_port "$TELE_PORT" "TeleAgent"
else
  [ ! -f "$TELE_PLIST" ] || echo "  TeleAgent  : 未启动（默认，去应用里点「启动」）"
fi
if launchctl print "$DOMAIN/$WB_LABEL" >/dev/null 2>&1; then
  check_port "$WB_PORT" "WorkBuddy"
fi
if launchctl print "$DOMAIN/$GPT_LABEL" >/dev/null 2>&1; then
  check_port "$GPT_PORT" "ChatGPT"
fi

echo
echo "完成。各智能体 Base URL（服务默认不启动，在应用里点「启动」）："
[ ! -f "$TELE_PLIST" ] || echo "  TeleAgent : http://127.0.0.1:$TELE_PORT/v1"
echo "  ChatGPT   : http://127.0.0.1:$GPT_PORT/v1（在 Codex 中登录 ChatGPT 后即可启动）"
if [ -f "$WB_PLIST" ]; then
  echo "  WorkBuddy : http://127.0.0.1:$WB_PORT/v1"
fi
echo "API Key 在 $CONF/api-key（也可点菜单栏「复制 API Key」）。"
echo "每个智能体的服务可以单独启停（菜单栏面板 / 设置页 / 智能体详情页）。"
