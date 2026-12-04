# 局域网互传

macOS 原生文件互传工具。两台 Mac 之间直接传文件，不用 SSH、不用网盘、不用 U 盘。
传 17G 这种大文件也能断点续传。

无第三方依赖，纯 Swift + AppKit/SwiftUI，App 本体 2 MB。

## 快速开始

```bash
git clone <本仓库地址> && cd LANTransfer
./build.sh          # 构建 build/局域网互传.app
./make_dmg.sh       # 可选：打包成 DMG
```

然后打开 App，两台电脑各做一步：

- **接收方**：切到「接收」页 → 点「开始监听」
- **发送方**：切到「发送」页 → 拖入文件 → 填对方 IP → 点「开始发送」

顶部标题栏显示的 IP 就是要告诉对方填的地址。

> 需要 macOS 13+ 和 Xcode 命令行工具（`xcode-select --install`）。

## 为什么不会像 rsync 那样失败

| rsync 方案 | 这个 App |
|---|---|
| 需要先开 SSH（macOS 上受全盘访问权限限制，容易卡住） | 不走 SSH，自带 TCP 服务 |
| IP 里的冒号会被当成端口，写成 `10:20:18:133` 就废 | IP 输入框独立，冒号分隔的 IP 直接填 |
| 中断后要重跑命令 | 自动识别 `.part` 文件，从断点续传 |
| 报错信息是 `unexpected end of file` 这类底层噪音 | 中文错误提示，日志里有每一步 |

## 功能

- **拖拽 / 选择文件**：支持文件、文件夹，目录会递归展开并保留结构
- **断点续传**：传输中断（拔网线、休眠、手动取消）后重连，从断点继续
- **已存在跳过**：目标目录里已有同名同大小的文件，自动跳过
- **端点加密**：数据块用 AES-GCM 256 加密封装，传错会立即报“解密校验失败”而不是悄悄写坏
- **实时进度**：速度、剩余时间、当前文件、总进度
- **两端核对清单**：接收方可以看到对方要发什么，自己勾选要收哪些
- **端口固定 7777**：防火墙需要放行该 App

## 命令行模式

App 内嵌了命令行，适合服务器或脚本场景（二进制在
`局域网互传.app/Contents/MacOS/LANTransfer`）：

```bash
BIN="build/局域网互传.app/Contents/MacOS/LANTransfer"

# 接收方：监听并保存到指定目录（--yes 表示自动全收，不问）
"$BIN" --receive --dir ~/Downloads --port 7777 --yes

# 发送方
"$BIN" --send 10.20.18.133 --port 7777 ~/Downloads/CSSO_懒人包.zip

# 自测：本机回环跑完整流程并校验字节
"$BIN" --selftest --size 1024

# 断点续传自测
"$BIN" --resume-test
```

## 跨平台说明

这个 App 是 macOS 原生程序，**另一端如果是 Windows / Linux**，有两种办法：

1. 让对方用相同协议的客户端（协议见下，纯 TCP，可以按 `Sources/LANTransfer/Protocol.swift` 实现）
2. 直接用系统自带方式：Windows 上 `python3 -m http.server` 或 SMB 共享，绕开这个工具

## 网络排错

**连不上对方**：
- 确认两台在同一网段：本机执行 `ifconfig | grep "inet "` 或看 App 标题栏的 IP
- macOS 防火墙：系统设置 → 网络 → 防火墙 → 选项，放行「局域网互传」
- 对方必须先在「接收」页看到「正在等待对方发送…」

**速度慢**：
- 千兆网理论上限约 110 MB/s，17G 大约 3 分钟
- Wi-Fi 环境下实际常见 20–50 MB/s
- 用网线直连两台 Mac 更快（会自动协商千兆）

**传输中断**：
- 重新点「开始发送」即可，会从断点继续
- 中断时会留下 `.<文件名>.part` 隐藏文件，传输完成才改名

## 安装

有两种包，按场景选：

### 自己用 / 拷给信得过的朋友 → DMG（推荐）

```bash
./build.sh          # 先构建 .app
./make_dmg.sh       # 再打成 DMG
```

打开 `build/局域网互传-1.0.0.dmg`，把「局域网互传」拖进 Applications 即可。

DMG 里还带了一个 **首次安装.command**。如果打开 App 时提示
「无法验证开发者」或「已损坏」，双击它，它会自动：

- 清除 macOS 的下载隔离标记（`xattr -cr`）
- 重新做一次本地签名
- 放行本地网络权限

之后就能正常双击打开。

### 命令行安装 → PKG

```bash
./build.sh --pkg
sudo installer -pkg "build/局域网互传-1.0.0.pkg" -target /
```

注意 `installer` 装到 `/Applications` 需要 root 权限。双击 pkg 则走图形向导。

### 关于 Gatekeeper（没有开发者账号）

App 是 **ad-hoc 签名**（`Signature=adhoc`，无 TeamIdentifier）。实测
`spctl --assess` 结果是 `rejected`。

这意味着：

| 场景 | 结果 |
|---|---|
| 在**本机**构建、本机运行 | 正常，无提示 |
| 拷给别人，别人双击 App | 会提示「无法验证开发者」 |
| 拷给别人，先运行「首次安装.command」 | 正常，无提示 |
| 拷给别人，手动去「隐私与安全性」点「仍要打开」 | 正常 |

没有 Apple 开发者账号（$99/年）就拿不到 `Developer ID` 证书，
也就做不到「别人双击完全无提示」——这是 macOS 的机制，绕不过去。
但用上面的方法，接收方只要多点一步，体验影响很小。

## 构建

```bash
./build.sh              # 构建 .app（自动检测证书）
./make_dmg.sh           # 打包成 DMG 分发用
./build.sh --pkg        # 打包成 .pkg 安装包
./build.sh --pkg --install   # 另外装到 /Applications
```

要求：macOS 13+，Xcode 命令行工具（`swiftc`），打包图标需要 Pillow。

脚本会自动检测钥匙串里的证书：
- 找到 `Developer ID Application` → 用正式证书签名并启用强化运行时
- 找到 `Developer ID Installer` → 安装包也做正式签名
- 都没找到 → 回退 ad-hoc 签名，本机可用，拷给别人需要手动放行

也可以显式指定：

```bash
SIGN_ID="Developer ID Application: Your Name (TEAMID)" \
INSTALLER_ID="Developer ID Installer: Your Name (TEAMID)" \
./build.sh --pkg
```

## 正式签名与公证（可选，需付费开发者账号）

如果以后想做到别人下载后**双击即装、零提示**，需要 Apple Developer Program（$99/年）。

1. 从 [Apple Developer](https://developer.apple.com/account/resources/certificates) 创建两张证书并安装到钥匙串：
   - `Developer ID Application`（签 .app）
   - `Developer ID Installer`（签 .pkg）
2. 生成 App 专用密码：https://appleid.apple.com → 登录与安全 → App 专用密码
3. 存一次公证凭据：

```bash
xcrun notarytool store-credentials lantransfer \
  --apple-id "你的AppleID" --team-id "你的TeamID" --password "xxxx-xxxx-xxxx-xxxx"
```

4. 一键完成签名、打包、提交公证、装订票据：

```bash
./sign_and_notarize.sh
```

`build.sh` 也会自动检测证书：只要钥匙串里有 `Developer ID Application`，
运行 `./build.sh --pkg` 就会自动用正式证书签名，不需要额外操作。

## 协议

纯 TCP，端口 7777，AES-GCM 加密。帧格式：

```
普通帧：type(1) + len(u16 小端) + AES-GCM combined
数据块：type(1) + len(u32 小端) + AES-GCM combined   （块 1 MiB，u16 装不下）
```

握手阶段（`hello` / `helloAck`）是明文，接收方生成 256 位会话密钥随 `helloAck` 发出，
之后所有帧都用该密钥加密。详见 `Protocol.swift`。
