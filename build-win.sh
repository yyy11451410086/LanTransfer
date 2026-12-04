#!/bin/bash
# 构建 Windows 版并打包成安装包
#
# 前置依赖（一次性）：
#   brew install go mingw-w64 nsis
#
# 用法：
#   ./build-win.sh            构建 exe + 安装包
#   ./build-win.sh --exe-only 只构建 exe
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

VERSION="1.0.0"
WIN_DIR="$ROOT/windows"
DIST="$WIN_DIR/dist"
INSTALLER_DIR="$WIN_DIR/installer"

# Go 环境（若未在 PATH 中，用用户目录安装的版本）
if ! command -v go >/dev/null 2>&1; then
    export PATH="$HOME/.local/go/bin:$PATH"
fi
if ! command -v go >/dev/null 2>&1; then
    echo "❌ 找不到 go，请先安装：brew install go"
    exit 1
fi
export GOPROXY="${GOPROXY:-https://goproxy.cn,direct}"

if ! command -v x86_64-w64-mingw32-gcc >/dev/null 2>&1; then
    echo "❌ 找不到 mingw-w64，请先安装：brew install mingw-w64"
    exit 1
fi

echo "==> 编译 Windows exe"
mkdir -p "$DIST"
cd "$WIN_DIR"
CGO_ENABLED=1 GOOS=windows GOARCH=amd64 \
    CC=x86_64-w64-mingw32-gcc \
    go build -ldflags="-s -w -H=windowsgui" -o "dist/LANTransfer.exe" .
echo "   $(ls -lh dist/LANTransfer.exe | awk '{print $5}')"

if [[ "${1:-}" == "--exe-only" ]]; then
    echo ""
    echo "✅ exe：$(pwd)/dist/LANTransfer.exe"
    exit 0
fi

if ! command -v makensis >/dev/null 2>&1; then
    echo "❌ 找不到 makensis，请先安装：brew install nsis"
    exit 1
fi

echo "==> 准备安装包资源"
mkdir -p "$INSTALLER_DIR"
cp dist/LANTransfer.exe "$INSTALLER_DIR/"

# 图标：从 Mac 版 icns 转 ico（若可用）
PYTHON_BIN="${PYTHON_BIN:-python3}"
if ! "$PYTHON_BIN" -c "import PIL" >/dev/null 2>&1; then
    PYTHON_BIN="/Users/yuhaoze/.dsh/dsh-runtimes/dsh-primary-runtime/dependencies/python/bin/python3"
fi
ICNS="$HOME/Downloads/LanTransfer/安装包/局域网互传.app/Contents/Resources/AppIcon.icns"
if [[ ! -f "$INSTALLER_DIR/app.ico" ]] && [[ -f "$ICNS" ]] && "$PYTHON_BIN" -c "import PIL" >/dev/null 2>&1; then
    "$PYTHON_BIN" - "$ICNS" "$INSTALLER_DIR/app.ico" <<'PYEOF'
import sys
from PIL import Image
img = Image.open(sys.argv[1]).convert("RGBA")
img.save(sys.argv[2], sizes=[(16,16),(24,24),(32,32),(48,48),(64,64),(128,128),(256,256)])
PYEOF
    echo "   已生成 app.ico"
fi

echo "==> 编译 NSIS 安装包"
( cd "$INSTALLER_DIR" && makensis -INPUTCHARSET UTF8 setup.nsi )

echo ""
echo "✅ 构建完成"
echo "   exe     ：$(pwd)/dist/LANTransfer.exe"
echo "   安装包  ：$(pwd)/dist/局域网互传-${VERSION}-setup.exe"
echo "   大小    ：$(ls -lh "dist/局域网互传-${VERSION}-setup.exe" | awk '{print $5}')"
