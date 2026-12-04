#!/bin/bash
# 构建 局域网互传.app，并可选择打包成 .pkg 安装包
#
# 用法：
#   ./build.sh                  只构建 .app（自动检测证书，有则正式签名）
#   ./build.sh --pkg            构建 .app 并打包 .pkg 安装包
#   ./build.sh --pkg --install  另外直接安装到 /Applications
#   ./build.sh --notarize       打包后提交公证并装订票据（需要先配置凭据）
#
# 正式签名需要环境变量：
#   SIGN_ID       应用的代码签名证书，例如 "Developer ID Application: Your Name (TEAMID)"
#   INSTALLER_ID  安装包证书，例如 "Developer ID Installer: Your Name (TEAMID)"（打包 .pkg 时需要）
# 没设置也不报错：自动回退到 ad-hoc 签名，本机可用，拷给别人需手动放行。
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="局域网互传"
EXEC_NAME="LANTransfer"
BUNDLE_ID="local.lantransfer.app"
VERSION="1.0.0"
BUILD_NUM="1"
MIN_MACOS="13.0"

OUT_APP="build/${APP_NAME}.app"
OUT_PKG="build/${APP_NAME}-${VERSION}.pkg"
ENTITLEMENTS="Resources/LANTransfer.entitlements"

DO_PKG=0
DO_INSTALL=0
DO_NOTARIZE=0
for arg in "$@"; do
    case "$arg" in
        --pkg)      DO_PKG=1 ;;
        --install)  DO_INSTALL=1 ;;
        --notarize) DO_NOTARIZE=1; DO_PKG=1 ;;
        *) echo "未知参数：$arg"; exit 1 ;;
    esac
done

# ---------------------------------------------------------------- 证书检测
detect_identity() {
    local kind="$1"          # application | installer
    local env_var="SIGN_ID"
    [[ "$kind" == "installer" ]] && env_var="INSTALLER_ID"
    local provided="${!env_var:-}"
    if [[ -n "$provided" ]] && security find-identity -v -p codesigning | grep -qF "$provided"; then
        echo "$provided"; return 0
    fi
    if [[ "$kind" == "installer" ]]; then
        security find-identity -v -p basic | grep -o '"Developer ID Installer: [^"]*"' | head -1 | tr -d '"' || true
    else
        security find-identity -v -p codesigning | grep -o '"Developer ID Application: [^"]*"' | head -1 | tr -d '"' || true
    fi
}

SIGN_ID_DETECTED="$(detect_identity application || true)"
INSTALLER_ID_DETECTED="$(detect_identity installer || true)"

echo "==> 清理旧产物"
rm -rf "$OUT_APP" build/LANTransfer build/AppIcon.iconset build/products build/scripts build/bin build/stage
rm -f "$OUT_PKG"
mkdir -p build

# ---------------------------------------------------------------- 图标
echo "==> 生成图标"
PYTHON_BIN="${PYTHON_BIN:-python3}"
if ! "$PYTHON_BIN" -c "import PIL" >/dev/null 2>&1; then
    PYTHON_BIN="/Users/yuhaoze/.dsh/dsh-runtimes/dsh-primary-runtime/dependencies/python/bin/python3"
fi
if "$PYTHON_BIN" -c "import PIL" >/dev/null 2>&1; then
    "$PYTHON_BIN" tools/make_icon.py build >/dev/null
    echo "   AppIcon.icns"
else
    echo "   ⚠️  未找到 Pillow，跳过图标（App 仍可正常运行）"
fi

# ---------------------------------------------------------------- 编译
echo "==> 编译（Swift Release）"
mkdir -p build/bin
ARCHS=("arm64")
if [[ "$(uname -m)" == "arm64" ]] && swiftc -target "x86_64-apple-macosx${MIN_MACOS}" \
        -typecheck Sources/LANTransfer/*.swift >/dev/null 2>&1; then
    ARCHS=("arm64" "x86_64")
fi

for arch in "${ARCHS[@]}"; do
    echo "   → ${arch}"
    swiftc \
        -O \
        -swift-version 5 \
        -target "${arch}-apple-macosx${MIN_MACOS}" \
        -o "build/bin/LANTransfer-${arch}" \
        Sources/LANTransfer/*.swift
done

if [[ ${#ARCHS[@]} -gt 1 ]]; then
    lipo -create -output build/LANTransfer \
        $(for a in "${ARCHS[@]}"; do echo "build/bin/LANTransfer-$a"; done)
    echo "   通用二进制：$(lipo -archs build/LANTransfer)"
else
    cp "build/bin/LANTransfer-${ARCHS[0]}" build/LANTransfer
fi

# ---------------------------------------------------------------- 组装 .app
echo "==> 组装 .app"
mkdir -p "$OUT_APP/Contents/MacOS" "$OUT_APP/Contents/Resources"
cp build/LANTransfer "$OUT_APP/Contents/MacOS/${EXEC_NAME}"
[[ -f build/AppIcon.icns ]] && cp build/AppIcon.icns "$OUT_APP/Contents/Resources/AppIcon.icns"

cat > "$OUT_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>               <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>        <string>${APP_NAME}</string>
    <key>CFBundleExecutable</key>         <string>${EXEC_NAME}</string>
    <key>CFBundleIdentifier</key>         <string>${BUNDLE_ID}</string>
    <key>CFBundleVersion</key>            <string>${BUILD_NUM}</string>
    <key>CFBundleShortVersionString</key> <string>${VERSION}</string>
    <key>CFBundlePackageType</key>        <string>APPL</string>
    <key>CFBundleIconFile</key>           <string>AppIcon</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>LSMinimumSystemVersion</key>     <string>${MIN_MACOS}</string>
    <key>LSApplicationCategoryType</key>  <string>public.app-category.utilities</string>
    <key>NSHighResolutionCapable</key>    <true/>
    <key>NSHumanReadableCopyright</key>   <string>局域网文件互传</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>用于在局域网内与另一台 Mac 直接传输文件。</string>
</dict>
</plist>
PLIST

/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$OUT_APP/Contents/Info.plist" >/dev/null

# ---------------------------------------------------------------- 签名
echo "==> 签名"
if [[ -n "$SIGN_ID_DETECTED" ]]; then
    echo "   证书：$SIGN_ID_DETECTED"
    codesign --force --options runtime --timestamp \
        --entitlements "$ENTITLEMENTS" \
        --sign "$SIGN_ID_DETECTED" "$OUT_APP"
    codesign --verify --strict --verbose=2 "$OUT_APP" 2>&1 | sed 's/^/   /'
else
    echo "   ⚠️  未找到 Developer ID Application 证书，使用 ad-hoc 签名"
    echo "      本机可正常使用；拷到别人的 Mac 上需要在"
    echo "      「系统设置 → 隐私与安全性」里点「仍要打开」"
    codesign --force --deep --sign - "$OUT_APP" 2>/dev/null || true
fi

echo ""
echo "✅ .app：$(pwd)/${OUT_APP}"

# ---------------------------------------------------------------- 打包 .pkg
if [[ $DO_PKG -eq 1 ]]; then
    echo ""
    echo "==> 打包安装包"
    mkdir -p build/products build/scripts

    # 安装前检测系统版本 / 端口，安装后去隔离 + 重签 + 防火墙
    if [[ -d pkg-scripts ]]; then
        cp pkg-scripts/preinstall pkg-scripts/postinstall build/scripts/
        chmod +x build/scripts/preinstall build/scripts/postinstall
        echo "   已加入环境检测脚本（preinstall / postinstall）"
    else
        echo "   ⚠️  未找到 pkg-scripts，跳过环境检测"
    fi

    # 用 --root 方式：让 payload 自带 Applications/ 前缀，
    # 这样双击安装（→ /Applications）和 installer -target 都能正确落位。
    rm -rf build/stage
    mkdir -p "build/stage/Applications"
    cp -R "$OUT_APP" "build/stage/Applications/"
    xattr -cr build/stage 2>/dev/null || true

    pkgbuild --root build/stage \
             --install-location / \
             --identifier "${BUNDLE_ID}.app" \
             --version "$VERSION" \
             --scripts build/scripts \
             build/products/component.pkg >/dev/null

    cat > build/products/distribution.xml <<DIST
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>${APP_NAME}</title>
    <organization>${BUNDLE_ID}</organization>
    <options customize="never" require-scripts="false" hostArchitectures="x86_64,arm64"/>
    <domains enable_localSystem="true" enable_currentUserHome="false" enable_anywhere="false"/>
    <allowed-os-versions>
        <os-version min="${MIN_MACOS}"/>
    </allowed-os-versions>
    <choices-outline>
        <line choice="default">
            <line choice="${BUNDLE_ID}.app"/>
        </line>
    </choices-outline>
    <choice id="default" visible="false"/>
    <choice id="${BUNDLE_ID}.app" visible="false">
        <pkg-ref id="${BUNDLE_ID}.app"/>
    </choice>
    <pkg-ref id="${BUNDLE_ID}.app" version="${VERSION}" onConclusion="none">component.pkg</pkg-ref>
</installer-gui-script>
DIST

    # distribution 里已不再引用 scripts，--resources 指向空目录避免重复打包
    mkdir -p build/products/resources
    PKG_ARGS=(--distribution build/products/distribution.xml
              --package-path build/products
              --resources build/products/resources
              --identifier "${BUNDLE_ID}.pkg"
              --version "$VERSION")

    if [[ -n "$INSTALLER_ID_DETECTED" ]]; then
        echo "   安装包证书：$INSTALLER_ID_DETECTED"
        PKG_ARGS+=(--sign "$INSTALLER_ID_DETECTED")
    else
        echo "   ⚠️  未找到 Developer ID Installer 证书，安装包不带签名"
    fi

    productbuild "${PKG_ARGS[@]}" "$OUT_PKG"

    echo ""
    echo "✅ 安装包：$(pwd)/${OUT_PKG}"
    echo "   双击安装，或：sudo installer -pkg \"$OUT_PKG\" -target /"
fi

# ---------------------------------------------------------------- 公证
if [[ $DO_NOTARIZE -eq 1 ]]; then
    echo ""
    echo "==> 提交公证"
    if [[ -z "${NOTARY_PROFILE:-}" ]]; then
        echo "   ⚠️  未设置 NOTARY_PROFILE，跳过。先配置一次凭据："
        echo "      xcrun notarytool store-credentials lantransfer \\"
        echo "        --apple-id 你的AppleID --team-id 你的TeamID --password App专用密码"
        echo "      然后：NOTARY_PROFILE=lantransfer ./build.sh --notarize"
    else
        xcrun notarytool submit "$OUT_PKG" --keychain-profile "$NOTARY_PROFILE" --wait
        xcrun stapler staple "$OUT_PKG"
        echo "✅ 已公证并装订票据"
    fi
fi

# ---------------------------------------------------------------- 安装
if [[ $DO_INSTALL -eq 1 ]]; then
    echo ""
    echo "==> 安装到 /Applications"
    rm -rf "/Applications/${APP_NAME}.app"
    cp -R "$OUT_APP" /Applications/
    echo "✅ 已安装：/Applications/${APP_NAME}.app"
fi

echo ""
echo "命令行模式：${OUT_APP}/Contents/MacOS/${EXEC_NAME} --selftest"
