#!/bin/sh
# build-menubar.sh — 把 menubar/Cowbell.swift 编译成 .app（无需 Xcode 工程）
#
# 产物：dist/Cowbell.app（通用二进制，macOS 13+，ad-hoc 签名）
# 用法：sh bin/build-menubar.sh [输出目录]
set -eu

DIR="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$DIR/menubar/Cowbell.swift"
OUT="${1:-$DIR/dist}"
APP="$OUT/Cowbell.app"
MACOS="$APP/Contents/MacOS"

command -v swiftc >/dev/null || { echo "缺少 swiftc：请安装 Xcode Command Line Tools（xcode-select --install）"; exit 1; }

rm -rf "$APP"
mkdir -p "$MACOS" "$APP/Contents/Resources"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "编译 arm64 …"
swiftc -O -swift-version 5 -target arm64-apple-macos13 -o "$TMP/arm64" "$SRC"
echo "编译 x86_64 …"
swiftc -O -swift-version 5 -target x86_64-apple-macos13 -o "$TMP/x86_64" "$SRC"
lipo -create "$TMP/arm64" "$TMP/x86_64" -output "$MACOS/Cowbell"
chmod 755 "$MACOS/Cowbell"

cat > "$APP/Contents/Info.plist" <<'PLISTEOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Cowbell</string>
  <key>CFBundleDisplayName</key><string>Cowbell</string>
  <key>CFBundleIdentifier</key><string>com.hu.cowbell.menubar</string>
  <key>CFBundleExecutable</key><string>Cowbell</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.3.0</string>
  <key>CFBundleVersion</key><string>3</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLISTEOF

# 应用图标（icon/make-icon.swift 生成）
if [ -f "$DIR/icon/AppIcon.icns" ]; then
  cp "$DIR/icon/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
else
  echo "警告：缺少 icon/AppIcon.icns，先运行 bin/make-icon 相关流程生成" >&2
fi

# 记录编译所用的源码指纹，装机脚本据此判断预编译产物是否过期
SWIFT_SHA="$(shasum -a 256 "$SRC" | cut -d' ' -f1)"
printf '{"swift_sha256":"%s","built_at":"%s"}\n' "$SWIFT_SHA" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  > "$APP/Contents/Resources/build-info.json"

codesign --force --sign - "$APP" >/dev/null 2>&1 || echo "（ad-hoc 签名跳过；本机运行不受影响）"

echo "完成：$APP"
lipo -archs "$MACOS/Cowbell"
