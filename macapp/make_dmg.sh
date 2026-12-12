#!/usr/bin/env bash
# 把 IMG2SVG.app 打成 DMG（内含「应用程序」快捷方式，拖进去即可安装）
# 用法：bash macapp/make_dmg.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$HERE/Info.plist" 2>/dev/null || echo 1.0)"
ARCH="$(uname -m)"
DIST="$HERE/dist"
STAGE="$DIST/stage"

echo "[dmg] 先确保 .app 是最新的"
bash "$HERE/build_app.sh" >/dev/null

# 文件名里的时间戳取自 .app 里真正写进去的构建号，保证 DMG 名与包内版本一致
BUILD_STAMP="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$HERE/IMG2SVG.app/Contents/Info.plist" 2>/dev/null || date +%Y%m%d.%H%M)"
STAMP="$(printf '%s' "$BUILD_STAMP" | tr '.' '-')"
OUT="$DIST/IMG2SVG-Toolkit-$VERSION-$STAMP-$ARCH.dmg"

rm -rf "$STAGE" "$OUT"
mkdir -p "$STAGE"
cp -R "$HERE/IMG2SVG.app" "$STAGE/"
ln -s /Applications "$STAGE/应用程序"

cat > "$STAGE/使用说明.txt" <<TXT
IMG2SVG Toolkit —— 图片转可编辑 SVG（本地推理，模型不上传）

版本
  应用版本 ${VERSION}（构建 ${BUILD_STAMP}）

安装
  把「IMG2SVG.app」拖到左边的「应用程序」文件夹即可（也可以直接在本窗口双击运行）。

首次运行
  系统会提示「无法验证开发者」（本应用为本地自行打包、未做公证）：
  右键点击 IMG2SVG.app → 打开 → 再点「打开」。

使用
  1. 双击启动后，窗口会自动弹出，菜单栏右上角出现一个图标；
  2. 窗口里就是完整界面：选图 → 开始生成 → 右侧实时看到 SVG 一点点画出来；
  3. 关掉窗口只是隐藏，程序仍在后台（模型留在显存里，下次秒开）；
  4. 点菜单栏图标可重新唤出窗口；右键图标 →「退出（卸载模型）」才真正退出并释放显存；
  5. 重复双击不会启动第二份，只会把已经在跑的那个窗口叫到前面。

依赖
  本应用是外壳，真正的推理需要项目目录里的 llama.cpp 与模型权重。
  项目目录：$ROOT
  （首次在一台新机器上，请先在项目目录执行：bash scripts/setup.sh）

日志
  $ROOT/logs/app.log   外壳自身日志
  $ROOT/logs/tray.log  后端启动日志
TXT

echo "[dmg] 生成 $OUT"
hdiutil create -volname "IMG2SVG Toolkit" -srcfolder "$STAGE" -fs HFS+ \
  -format UDZO -imagekey zlib-level=9 -ov "$OUT" >/dev/null

rm -rf "$STAGE"
echo "[dmg] 完成"
ls -lh "$OUT" | awk '{print "      " $9 "  " $5}'
echo "      版本 ${VERSION}（构建 ${BUILD_STAMP}）"
echo "      双击 DMG → 把应用拖进「应用程序」；或在本窗口直接双击运行。"