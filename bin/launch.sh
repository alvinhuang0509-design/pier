#!/bin/sh
# launch.sh — launchd 入口包装器（由 plist 以 /bin/sh 调用）
#
# 每个已桥接智能体一个独立的 launchd 任务，调用本脚本时传入它自己的 provider 与端口：
#   launch.sh <provider> <port>
# 例如：launch.sh teleagent 8642 / launch.sh workbuddy 8643 / launch.sh chatgpt 8644
#
# 自己发现全部路径，plist 里不放任何秘密：
#   BRIDGE_DIR  从本脚本位置反推，所以换成别的安装目录也能跑
#   NODE        优先 $TELEAGENT_NODE，其次配置目录里的 node-path，最后 PATH 里的 node
#   CONF        ~/.config/pier（api-key / safe-storage.key / install-id）
set -eu

BRIDGE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONF="$HOME/.config/pier"

PROVIDER="${1:-teleagent}"
PORT="${2:-}"

case "$PROVIDER" in
  teleagent) DEFPORT=8642 ;;
  workbuddy) DEFPORT=8643 ;;
  chatgpt) DEFPORT=8644 ;;
  *) echo "launch.sh: 未知 provider '$PROVIDER'" >&2; exit 78 ;;
esac
[ -n "${PORT:-}" ] || PORT="$DEFPORT"

if [ -n "${TELEAGENT_NODE:-}" ]; then
  NODE="$TELEAGENT_NODE"
elif [ -f "$CONF/node-path" ]; then
  NODE="$(tr -d '\r\n' < "$CONF/node-path")"
else
  NODE="$(command -v node || true)"
fi
[ -x "$NODE" ] || { echo "launch.sh: 找不到可执行的 node（$NODE）" >&2; exit 78; }

if [ "$PROVIDER" = teleagent ] && [ -z "${TELEAGENT_SAFE_STORAGE_PASSWORD_FILE:-}" ] && [ -f "$CONF/safe-storage.key" ]; then
  export TELEAGENT_SAFE_STORAGE_PASSWORD_FILE="$CONF/safe-storage.key"
fi

if [ "$PROVIDER" = teleagent ] && [ -z "${TELEAGENT_INSTALL_ID:-}" ] && [ -f "$CONF/install-id" ]; then
  export TELEAGENT_INSTALL_ID="$(tr -d '\r\n' < "$CONF/install-id")"
fi

set -- --port "$PORT" --host 127.0.0.1 --provider "$PROVIDER"
if [ -f "$CONF/api-key" ]; then
  BRIDGE_API_KEY="$(tr -d '\r\n' < "$CONF/api-key")"
  export BRIDGE_API_KEY
fi

exec "$NODE" "$BRIDGE_DIR/server.mjs" "$@"
