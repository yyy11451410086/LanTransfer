; 局域网互传 - Windows 安装包脚本（含环境检测）
; NSIS 3.x + Unicode

!define PRODUCT_NAME "局域网互传"
!define PRODUCT_VERSION "1.0.0"
!define PRODUCT_PUBLISHER "LANTransfer"
!define PRODUCT_EXE "LANTransfer.exe"
!define PRODUCT_ID "LANTransfer"
!define APP_PORT 7777

Unicode true

Name "${PRODUCT_NAME}"
OutFile "..\dist\局域网互传-${PRODUCT_VERSION}-setup.exe"
InstallDir "$PROGRAMFILES64\${PRODUCT_NAME}"
InstallDirRegKey HKLM "Software\${PRODUCT_ID}" "InstallDir"
RequestExecutionLevel admin
SetCompressor /SOLID lzma

!include "MUI2.nsh"
!include "x64.nsh"
!include "LogicLib.nsh"
!include "FileFunc.nsh"

!define MUI_ABORTWARNING
!define MUI_ICON "app.ico"
!define MUI_UNICON "app.ico"

!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!define MUI_FINISHPAGE_RUN "$INSTDIR\${PRODUCT_EXE}"
!define MUI_FINISHPAGE_RUN_TEXT "立即运行 ${PRODUCT_NAME}"
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "SimpChinese"

; ---------------------------------------------------------------- 工具函数
; 简单去空白（NSIS 没有内建 Trim）
!macro Trim in out
    StrCpy ${out} ${in}
    ${Do}
        StrCpy $9 ${out} 1
        ${If} $9 == " "
        ${OrIf} $9 == "$\r"
        ${OrIf} $9 == "$\n"
        ${OrIf} $9 == "$\t"
            StrCpy ${out} ${out} "" 1
        ${Else}
            ${ExitDo}
        ${EndIf}
    ${Loop}
    ${Do}
        StrCpy $9 ${out} -1
        ${If} $9 == " "
        ${OrIf} $9 == "$\r"
        ${OrIf} $9 == "$\n"
        ${OrIf} $9 == "$\t"
            StrCpy ${out} ${out} -1
        ${Else}
            ${ExitDo}
        ${EndIf}
    ${Loop}
!macroend



; 检查 Windows 版本：Win10 = 10.0
; 返回 $0 = 主版本号
Function GetWindowsVersion
    ClearErrors
    ReadRegStr $0 HKLM "SOFTWARE\Microsoft\Windows NT\CurrentVersion" "CurrentMajorVersionNumber"
    ${If} ${Errors}
        ; 老系统（Win8.1 及以下）没有这个键
        StrCpy $0 "6"
    ${EndIf}
FunctionEnd

; 检测端口是否被占用。
; 输入：$2 = 端口
; 输出：$1 = "" 表示空闲；否则为占用进程的 PID
; 说明：用 PowerShell 直接返回 PID，避免在 NSIS 里做字符串切分。
Function CheckPort
    Push $0
    Push $3
    nsExec::ExecToStack /TIMEOUT=8000 \
        'powershell -NoProfile -NonInteractive -Command "$$l = Get-NetTCPConnection -LocalPort $2 -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty OwningProcess; if ($$l) { $$l }"'
    Pop $0
    Pop $3
    ; 去掉空白
    !insertmacro Trim $3 $3
    StrCpy $1 "$3"
    Pop $3
    Pop $0
FunctionEnd

; 根据 PID 取进程名
; 输入：$2 = PID
; 输出：$1 = 进程名，失败则为 "未知程序"
Function GetProcessName
    Push $0
    Push $3
    nsExec::ExecToStack /TIMEOUT=8000 \
        'powershell -NoProfile -NonInteractive -Command "(Get-Process -Id $2 -ErrorAction SilentlyContinue).ProcessName"'
    Pop $0
    Pop $3
    !insertmacro Trim $3 $3
    ${If} $3 == ""
        StrCpy $1 "未知程序"
    ${Else}
        StrCpy $1 "$3.exe"
    ${EndIf}
    Pop $3
    Pop $0
FunctionEnd



; 检查 VC++ 2015-2022 x64 运行库是否已安装
; 返回 $2：1 = 已装，0 = 未装
Function CheckVCRedist
    StrCpy $2 "0"
    ; x64 运行库的注册表键
    ReadRegDWORD $0 HKLM "SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64" "Installed"
    ${If} $0 == "1"
        StrCpy $2 "1"
        Return
    ${EndIf}
    ; 有些版本只写 version 键
    ReadRegStr $0 HKLM "SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64" "Version"
    ${If} $0 != ""
        StrCpy $2 "1"
    ${EndIf}
FunctionEnd

; ---------------------------------------------------------------- 初始化：环境预检

Function .onInit
    ; 64 位检查
    ${IfNot} ${RunningX64}
        MessageBox MB_ICONSTOP|MB_OK \
            "本程序只支持 64 位 Windows。$\r$\n$\r$\n请使用 64 位系统，或联系提供者获取 32 位版本。"
        Abort
    ${EndIf}
    SetRegView 64

    ; ---- 系统版本检测 ----
    Call GetWindowsVersion
    ${If} $0 < "10"
        ; Win7/8 需要 VC++ 运行库，且较旧；这里提示但仍允许继续
        MessageBox MB_ICONEXCLAMATION|MB_YESNO \
            "检测到你的 Windows 版本较旧（Windows $0）。$\r$\n$\r$\n本程序建议在 Windows 10 或更高版本使用。在旧系统上可能需要额外的运行库，且部分界面可能显示异常。$\r$\n$\r$\n仍要继续安装吗？" \
            IDYES vc_check IDNO abort_install
    ${EndIf}

    vc_check:
    ; ---- VC++ 运行库检测（仅在 Win10 以下才真正需要）----
    Call CheckVCRedist
    ${If} $2 == "0"
        ${If} $0 < "10"
            MessageBox MB_ICONEXCLAMATION|MB_YESNO \
                "检测到系统缺少 Microsoft Visual C++ 运行库，本程序在旧版 Windows 上需要它才能运行。$\r$\n$\r$\n安装包已附带该运行库，是否在安装过程中一并安装？$\r$\n$\r$\n（选择「否」则跳过，若程序无法启动可手动安装）" \
                IDYES vc_ok IDNO vc_ok
            StrCpy $R0 "1"    ; 标记需要安装 VC++
        ${Else}
            ; Win10+ 自带 UCRT，通常无需额外运行库
            StrCpy $R0 "0"
        ${EndIf}
    ${Else}
        StrCpy $R0 "0"
    ${EndIf}

    vc_ok:
    ; ---- 端口占用检测 ----
    Call CheckPort
    ${If} $1 != ""
        ; $1 是 PID，转成进程名
        StrCpy $2 "$1"
        Call GetProcessName
        MessageBox MB_ICONEXCLAMATION|MB_YESNO \
            "端口 ${APP_PORT} 已被占用。$\r$\n$\r$\n占用进程：$1$\r$\n$\r$\n如果继续安装，程序仍可发送文件，但「接收」功能需要在对方发送前释放该端口（关闭占用 ${APP_PORT} 的程序）。$\r$\n$\r$\n仍要继续吗？" \
            IDYES port_ok IDNO abort_install
    ${EndIf}

    port_ok:
    Return

    abort_install:
    Abort
FunctionEnd

; ---------------------------------------------------------------- 安装

Section "主程序" SecMain
    SectionIn RO
    SetOutPath "$INSTDIR"
    SetOverwrite on

    File "LANTransfer.exe"
    File "使用说明.txt"

    ; ---- 按需安装 VC++ 运行库 ----
    ; Win10+ 自带 UCRT，无需安装；仅旧系统才下载。
    ; 运行时下载而非内嵌，避免给所有用户增加 24MB。
    ${If} $R0 == "1"
        DetailPrint "正在下载 Visual C++ 运行库…"
        SetOutPath "$TEMP"
        NSISdl::download "https://aka.ms/vs/17/release/vc_redist.x64.exe" "$TEMP\vc_redist.x64.exe"
        Pop $0
        ${If} $0 == "success"
            DetailPrint "正在安装 Visual C++ 运行库…"
            nsExec::ExecToLog '"$TEMP\vc_redist.x64.exe" /install /quiet /norestart'
            Pop $0
            Delete "$TEMP\vc_redist.x64.exe"
            ${If} $0 == "0"
            ${OrIf} $0 == "3010"
                DetailPrint "VC++ 运行库安装完成"
            ${Else}
                DetailPrint "VC++ 运行库安装返回码 $0"
            ${EndIf}
        ${Else}
            DetailPrint "下载失败：$0"
            MessageBox MB_ICONEXCLAMATION|MB_OK \
                "无法自动下载 Visual C++ 运行库（网络问题）。$\r$\n$\r$\n程序仍会正常安装。若之后无法启动，请手动下载安装：$\r$\n$\r$\nhttps://aka.ms/vs/17/release/vc_redist.x64.exe"
        ${EndIf}
        SetOutPath "$INSTDIR"
    ${Else}
        DetailPrint "跳过 VC++ 运行库（系统已内置 UCRT）"
    ${EndIf}

    ; ---- 快捷方式 ----
    CreateDirectory "$SMPROGRAMS\${PRODUCT_NAME}"
    CreateShortcut "$SMPROGRAMS\${PRODUCT_NAME}\${PRODUCT_NAME}.lnk" "$INSTDIR\${PRODUCT_EXE}"
    CreateShortcut "$SMPROGRAMS\${PRODUCT_NAME}\卸载.lnk" "$INSTDIR\uninstall.exe"
    CreateShortcut "$DESKTOP\${PRODUCT_NAME}.lnk" "$INSTDIR\${PRODUCT_EXE}"

    ; ---- 注册表 ----
    WriteRegStr HKLM "Software\${PRODUCT_ID}" "InstallDir" "$INSTDIR"
    WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\${PRODUCT_ID}" "DisplayName" "${PRODUCT_NAME}"
    WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\${PRODUCT_ID}" "DisplayVersion" "${PRODUCT_VERSION}"
    WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\${PRODUCT_ID}" "Publisher" "${PRODUCT_PUBLISHER}"
    WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\${PRODUCT_ID}" "DisplayIcon" "$INSTDIR\${PRODUCT_EXE}"
    WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\${PRODUCT_ID}" "UninstallString" "$\"$INSTDIR\uninstall.exe$\""
    WriteRegDWORD HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\${PRODUCT_ID}" "NoModify" 1
    WriteRegDWORD HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\${PRODUCT_ID}" "NoRepair" 1

    WriteUninstaller "$INSTDIR\uninstall.exe"

    ; ---- 防火墙：放行 7777（仅私有和域网络，不暴露公网）----
    DetailPrint "正在配置防火墙…"
    nsExec::ExecToLog 'netsh advfirewall firewall delete rule name="${PRODUCT_NAME}"'
    nsExec::ExecToLog 'netsh advfirewall firewall add rule name="${PRODUCT_NAME}" dir=in action=allow protocol=TCP localport=${APP_PORT} profile=private,domain'

    DetailPrint "安装完成"
SectionEnd

; ---------------------------------------------------------------- 卸载

Section "Uninstall"
    ; 结束正在运行的进程
    nsExec::ExecToLog 'taskkill /F /IM ${PRODUCT_EXE}'

    Delete "$INSTDIR\${PRODUCT_EXE}"
    Delete "$INSTDIR\使用说明.txt"
    Delete "$INSTDIR\uninstall.exe"
    RMDir "$INSTDIR"

    Delete "$SMPROGRAMS\${PRODUCT_NAME}\${PRODUCT_NAME}.lnk"
    Delete "$SMPROGRAMS\${PRODUCT_NAME}\卸载.lnk"
    RMDir "$SMPROGRAMS\${PRODUCT_NAME}"
    Delete "$DESKTOP\${PRODUCT_NAME}.lnk"

    DeleteRegKey HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\${PRODUCT_ID}"
    DeleteRegKey HKLM "Software\${PRODUCT_ID}"

    nsExec::ExecToLog 'netsh advfirewall firewall delete rule name="${PRODUCT_NAME}"'
SectionEnd
