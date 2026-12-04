#!/bin/bash
# 正式签名 + 公证的完整流程
#
# 前置条件（一次性）：
#   1. 加入 Apple Developer Program，从 https://developer.apple.com/account/resources/certificates
#      创建两个证书并双击安装到「钥匙串」：
#        - Developer ID Application（给 .app 签名）
#        - Developer ID Installer  （给 .pkg 签名）
#   2. 生成一个 App 专用密码：https://appleid.apple.com → 登录与安全 → App 专用密码
#   3. 存一次公证凭据：
#        xcrun notarytool store-credentials lantransfer \
#          --apple-id "你的AppleID" --team-id "你的TeamID" --password "xxxx-xxxx-xxxx-xxxx"
#
# 使用：
#   ./sign_and_notarize.sh
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="局域网互传"
VERSION="1.0.0"
OUT_PKG="build/${APP_NAME}-${VERSION}.pkg"
NOTARY_PROFILE="${NOTARY_PROFILE:-lantransfer}"

echo "==> 检查证书"
SIGN_ID="$(security find-identity -v -p codesigning | grep -o '"Developer ID Application: [^"]*"' | head -1 | tr -d '"' || true)"
INSTALLER_ID="$(security find-identity -v -p basic | grep -o '"Developer ID Installer: [^"]*"' | head -1 | tr -d '"' || true)"

if [[ -z "$SIGN_ID" ]]; then
    echo "❌ 没找到 Developer ID Application 证书。"
    echo "   请到 https://developer.apple.com/account/resources/certificates 创建并安装。"
    echo "   已安装的证书列表："
    security find-identity -v -p codesigning | sed 's/^/     /'
    exit 1
fi
if [[ -z "$INSTALLER_ID" ]]; then
    echo "❌ 没找到 Developer ID Installer 证书（打包 .pkg 签名需要）。"
    exit 1
fi

echo "   应用证书：$SIGN_ID"
echo "   安装包证书：$INSTALLER_ID"

echo ""
echo "==> 用正式证书构建 .pkg"
SIGN_ID="$SIGN_ID" INSTALLER_ID="$INSTALLER_ID" ./build.sh --pkg

echo ""
echo "==> 验证签名"
codesign --verify --strict --verbose=2 "build/${APP_NAME}.app" 2>&1 | sed 's/^/   /'
spctl --assess --type install -vv "$OUT_PKG" 2>&1 | sed 's/^/   /' || true

echo ""
echo "==> 提交 Apple 公证（通常 1–5 分钟）"
xcrun notarytool submit "$OUT_PKG" --keychain-profile "$NOTARY_PROFILE" --wait

echo ""
echo "==> 装订公证票据"
xcrun stapler staple "$OUT_PKG"
xcrun stapler validate "$OUT_PKG"

echo ""
echo "✅ 完成：已签名并公证的安装包"
echo "   $(pwd)/${OUT_PKG}"
echo ""
echo "   分发这个文件即可，别人双击安装不会有任何拦截提示。"
