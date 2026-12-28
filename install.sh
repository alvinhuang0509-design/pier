#!/bin/sh
# Pier 一键安装入口
#
#   sh install.sh                 # 装后台服务 + 菜单栏程序（幂等，可重复执行来升级）
#   sh install.sh --no-menubar    # 只装后台服务
#   sh install.sh --status        # 查看状态
#   sh install.sh --remove        # 卸载启动项
#
# 也支持「管道一键安装」——不在仓库目录里运行时自动获取源码再装：
#
#   curl -fsSL https://raw.githubusercontent.com/alvinhuang0509-design/pier/main/install.sh | sh
#
# 可用环境变量覆盖：
#   PIER_REPO   源码仓库地址（默认 https://github.com/alvinhuang0509-design/pier.git）
#   PIER_DIR    源码落地目录（默认 ~/pier）
#
# 这个脚本只是入口，真正干活的是 bin/install-daemon.sh。
set -eu

REPO="${PIER_REPO:-https://github.com/alvinhuang0509-design/pier.git}"
TARGET="${PIER_DIR:-$HOME/pier}"

HERE="$(cd "$(dirname "$0")" && pwd)"

if [ ! -f "$HERE/bin/install-daemon.sh" ]; then
  # ---------------------------------------------------------------- 自举模式
  # 走到这里说明是通过 curl | sh 执行的（$0 是 sh，脚本自身没有随附文件）。
  # 先把仓库取到本地，再交给仓库里的安装脚本——保证行为和 git clone 完全一致。
  echo "== 获取 Pier 源码 =="
  echo "   仓库: $REPO"
  echo "   目录: $TARGET"

  command -v git >/dev/null 2>&1 || {
    echo "✗ 需要 git 才能一键安装。请先装 Xcode 命令行工具：" >&2
    echo "    xcode-select --install" >&2
    echo "  或改成手动方式：git clone $REPO ~/pier && sh ~/pier/install.sh" >&2
    exit 1
  }

  if [ -d "$TARGET/.git" ]; then
    echo "   已有仓库，拉取最新版本…"
    git -C "$TARGET" fetch --depth 1 origin >/dev/null 2>&1 || true
    git -C "$TARGET" pull --ff-only >/dev/null 2>&1 || {
      echo "! 自动更新失败（可能有本地改动），继续用现有副本安装。" >&2
    }
  else
    if [ -e "$TARGET" ] && [ -n "$(ls -A "$TARGET" 2>/dev/null || true)" ]; then
      echo "✗ $TARGET 已存在且不是 git 仓库，也不想覆盖你的文件。" >&2
      echo "  请换一个目录：PIER_DIR=~/pier-src sh install.sh" >&2
      exit 1
    fi
    git clone --depth 1 "$REPO" "$TARGET" || {
      echo "✗ 拉取源码失败。检查网络，或手动 clone：git clone $REPO ~/pier" >&2
      exit 1
    }
  fi
  echo
  exec /bin/sh "$TARGET/install.sh" "$@"
fi

exec /bin/sh "$HERE/bin/install-daemon.sh" "$@"
