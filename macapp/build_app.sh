#!/usr/bin/env bash
# 把 main.swift 打成可双击的 IMG2SVG.app（ad-hoc 签名，仅本机使用）
# 用法：bash macapp/build_app.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
APP="$HERE/IMG2SVG.app"
BIN="$APP/Contents/MacOS/IMG2SVG"

command -v swiftc >/dev/null 2>&1 || { echo "需要 Xcode Command Line Tools：xcode-select --install"; exit 1; }

echo "[build] 清理 -> $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "[build] 编译 Swift"
swiftc -O -target "$(uname -m)-apple-macos13.0" \
  "$HERE/main.swift" -o "$BIN" \
  -framework AppKit -framework WebKit

cp "$HERE/Info.plist" "$APP/Contents/Info.plist"
printf '%s' "$ROOT" > "$APP/Contents/Resources/home.txt"    # 记住项目路径

# 应用图标（icon/AppIcon.svg 是矢量源，AppIcon.icns 是编译产物）
if [ -f "$HERE/AppIcon.icns" ]; then
  cp "$HERE/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi

# 把构建时间写进 CFBundleVersion，方便在「关于」和 Finder 里区分包是哪天打的
BUILD_STAMP="$(date +%Y%m%d.%H%M)"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_STAMP" "$APP/Contents/Info.plist" 2>/dev/null || true

echo "[build] ad-hoc 签名"
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || echo "   （签名跳过，仍可在本机运行）"

echo "[build] 完成：$APP"
echo "        打包时间（CFBundleVersion）：$BUILD_STAMP"
echo "        双击启动；托盘图标左键开关窗口，右键菜单可退出并卸载模型。"
du -sh "$APP"