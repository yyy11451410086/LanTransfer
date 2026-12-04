#!/bin/bash
# 制作分发用的 DMG 磁盘映像（无需开发者账号）
#
# 用法：./make_dmg.sh
# 产物：build/局域网互传-<版本>.dmg
#
# DMG 里包含：
#   - 局域网互传.app
#   - Applications 快捷方式（拖进去即可安装）
#   - 首次安装.command（去掉隔离属性，解决 Gatekeeper 拦截）
#   - 使用说明.txt
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="局域网互传"
VERSION="1.0.0"
APP="build/${APP_NAME}.app"
OUT_DMG="build/${APP_NAME}-${VERSION}.dmg"
STAGE="build/dmg-stage"

[[ -d "$APP" ]] || { echo "❌ 找不到 $APP，先运行 ./build.sh"; exit 1; }

echo "==> 准备暂存目录"
rm -rf "$STAGE" "$OUT_DMG"
mkdir -p "$STAGE"

cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"

cp "Resources/首次安装.command" "$STAGE/"
chmod 755 "$STAGE/首次安装.command"

cat > "$STAGE/使用说明.txt" <<'TXT'
局域网互传 —— 使用说明
================================

安装
----
1. 把「局域网互传」拖到左边的 Applications 文件夹
2. 到「应用程序」里双击打开

如果提示「无法验证开发者」或者「已损坏」：
  - 方法一：到 系统设置 → 隐私与安全性，页面下方点「仍要打开」
  - 方法二：在本 DMG 里双击「首次安装.command」，按提示操作

卸载
----
把「应用程序」里的 局域网互传.app 删掉即可。

使用
----
两台 Mac 都装好之后：

  接收方：打开 App → 切到「接收」→ 点「开始监听」
  发送方：打开 App → 拖入文件 → 填对方 IP → 点「开始发送」

顶部显示的 IP 就是别人要填的地址。同一个 Wi-Fi 或网线直连都行。
传输中断了直接重新发送，会从断点续传。

网络权限
--------
第一次接收时，macOS 会弹窗问「是否允许局域网互传接受传入的网络连接」，
点「允许」。如果误点了不允许，到
系统设置 → 隐私与安全性 → 本地网络，把它打开。

端口 7777。
TXT

echo "==> 生成 DMG"
hdiutil create -volname "${APP_NAME}" \
               -srcfolder "$STAGE" \
               -ov -format UDZO \
               -fs APFS \
               "$OUT_DMG" >/dev/null

rm -rf "$STAGE"

# DMG 本身也签一下（ad-hoc 即可，不需要开发者账号）。
# 作用：挂载时不会有「映像未签名」的额外警告，但仍然过不了 Gatekeeper 的公证检查。
if codesign --force --sign - "$OUT_DMG" 2>/dev/null; then
    echo "==> DMG 已本地签名"
fi

echo ""
echo "✅ DMG：$(pwd)/${OUT_DMG}"
echo "   大小：$(du -h "$OUT_DMG" | cut -f1)"
