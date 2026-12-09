#!/bin/sh
# launch.sh — launchd 入口包装器（由 plist 以 /bin/sh 调用）
#
# 自己发现全部路径，plist 里不放任何秘密：
#   BRIDGE_DIR  从本脚本位置反推，所以换成别的安装目录也能跑
#   NODE        优先 $TELEAGENT_NODE，其次配置目录里的 node-path，最后 PATH 里的 node
#   CONF        ~/.config/cowbell（api-key / safe-storage.key / install-id）
set -eu

BRIDGE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONF="$HOME/.config/cowbell"

if [ -n "${TELEAGENT_NODE:-}" ]; then
  NODE="$TELEAGENT_NODE"
elif [ -f "$CONF/node-path" ]; then
  NODE="$(tr -d '\r\n' < "$CONF/node-path")"
else
  NODE="$(command -v node || true)"
fi
[ -x "$NODE" ] || { echo "launch.sh: 找不到可执行的 node（$NODE）" >&2; exit 78; }

if [ -z "${TELEAGENT_SAFE_STORAGE_PASSWORD_FILE:-}" ] && [ -f "$CONF/safe-storage.key" ]; then
  export TELEAGENT_SAFE_STORAGE_PASSWORD_FILE="$CONF/safe-storage.key"
fi

if [ -z "${TELEAGENT_INSTALL_ID:-}" ] && [ -f "$CONF/install-id" ]; then
  export TELEAGENT_INSTALL_ID="$(tr -d '\r\n' < "$CONF/install-id")"
fi

set -- --port 8642 --host 127.0.0.1
if [ -f "$CONF/api-key" ]; then
  set -- "$@" --api-key "$(tr -d '\r\n' < "$CONF/api-key")"
fi

exec "$NODE" "$BRIDGE_DIR/server.mjs" "$@"
