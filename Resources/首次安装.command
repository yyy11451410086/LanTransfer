#!/bin/bash
# 首次安装辅助脚本（没有开发者账号时用）
#
# 为什么需要它：App 没有 Apple 开发者签名，macOS 的 Gatekeeper 会在**别人的电脑**上
# 拦截它。这个脚本用系统自带的 xattr 去掉「已下载」隔离标记，之后双击即可正常运行。
#
# 用法：在「应用程序」文件夹里右键本脚本 → 打开方式 → 终端；
#       或者终端里执行：bash ~/Downloads/首次安装.command
set -euo pipefail

APP="/Applications/局域网互传.app"
BUNDLE_ID="local.lantransfer.app"

echo "==============================================="
echo "   局域网互传 · 首次安装辅助"
echo "==============================================="
echo ""

# 1. 找到 App
if [[ ! -d "$APP" ]]; then
    # 没装到 /Applications，试着从用户目录找
    for cand in "$HOME/Applications/局域网互传.app" "/Applications/局域网互传.app"; do
        if [[ -d "$cand" ]]; then APP="$cand"; break; fi
    done
fi

if [[ ! -d "$APP" ]]; then
    echo "❌ 没找到「局域网互传.app」。"
    echo "   请先把 App 拖进「应用程序」文件夹，再运行本脚本。"
    echo ""
    read -r -p "按回车退出…" _
    exit 1
fi

echo "找到 App：$APP"
echo ""

# 2. 去掉隔离属性
echo "[1/3] 清除下载隔离标记…"
xattr -cr "$APP" 2>/dev/null && echo "      完成" || echo "      （无需处理）"

# 3. 重新做本地签名（清 xattr 后签名缓存可能失效）
echo "[2/3] 本地重新签名…"
if codesign --force --deep --sign - "$APP" 2>/dev/null; then
    echo "      完成"
else
    echo "      ⚠️  签名失败，不影响使用"
fi

# 4. 给 App 单独放行防火墙（接收端需要被局域网访问）
echo "[3/3] 检查网络权限…"
if /usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate 2>/dev/null | grep -q enabled; then
    # 需要管理员权限，失败也继续
    if sudo -n true 2>/dev/null || true; then
        sudo /usr/libexec/ApplicationFirewall/socketfilterfw --add "$APP" >/dev/null 2>&1 || true
        sudo /usr/libexec/ApplicationFirewall/socketfilterfw --unblockapp "$APP" >/dev/null 2>&1 || true
    fi
    echo "      防火墙已开启，首次接收时系统会弹窗询问，选「允许」即可"
else
    echo "      防火墙未开启，无需处理"
fi

echo ""
echo "✅ 安装完成！现在可以打开「局域网互传」了。"
echo ""
echo "   提示：如果打开时仍然提示「无法验证开发者」，"
echo "   到 系统设置 → 隐私与安全性，页面下方点「仍要打开」。"
echo ""

read -r -p "按回车关闭本窗口…" _
