#!/bin/sh
# Cowbell 一键安装入口
#
#   sh install.sh                 # 装后台服务 + 菜单栏小图标（幂等，可重复执行来升级）
#   sh install.sh --no-menubar    # 只装后台服务
#   sh install.sh --status        # 查看状态
#   sh install.sh --remove        # 卸载启动项
#
# 这个脚本只是入口，真正干活的是 bin/install-daemon.sh。
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
[ -f "$HERE/bin/install-daemon.sh" ] || {
  echo "✗ 安装文件不完整：$HERE/bin/install-daemon.sh 不存在。" >&2
  echo "  请确认是从完整的仓库目录运行（git clone 后进入目录再执行）。" >&2
  exit 1
}

exec /bin/sh "$HERE/bin/install-daemon.sh" "$@"
