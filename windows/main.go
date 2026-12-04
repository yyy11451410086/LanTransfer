// Package main 局域网互传 Windows 版。
//
// 与 macOS 版协议完全兼容，可跨平台互传。
package main

import (
	"fmt"
	"image/color"
	"log"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"fyne.io/fyne/v2"
	"fyne.io/fyne/v2/app"
	"fyne.io/fyne/v2/canvas"
	"fyne.io/fyne/v2/container"
	"fyne.io/fyne/v2/dialog"
	"fyne.io/fyne/v2/layout"
	"fyne.io/fyne/v2/storage"
	"fyne.io/fyne/v2/theme"
	"fyne.io/fyne/v2/widget"

	"lantransfer/internal/proto"
)

var (
	accent = color.NRGBA{R: 56, G: 130, B: 250, A: 255}
	green  = color.NRGBA{R: 52, G: 199, B: 89, A: 255}
	gray   = color.NRGBA{R: 140, G: 140, B: 140, A: 255}
)

// App 界面状态。
type App struct {
	fyneApp fyne.App
	win     fyne.Window

	mu        sync.Mutex
	logLines  []string
	busy      bool
	listening bool
	listener  net.Listener
	cancel    *bool

	// 发送页
	sendFiles  []string
	filesBox   *fyne.Container
	totalLabel *widget.Label
	ipEntry    *widget.Entry
	sendBar    *widget.ProgressBar
	speedLabel *widget.Label
	sendBtn    *widget.Button

	// 接收页
	saveDir    string
	saveLabel  *widget.Label
	listenLbl  *widget.Label
	listenBtn  *widget.Button
	recvBar    *widget.ProgressBar
	recvSpeed  *widget.Label

	logBox *widget.Entry
}

func main() {
	a := &App{}
	a.fyneApp = app.NewWithID("local.lantransfer.win")
	a.win = a.fyneApp.NewWindow("局域网互传")
	a.win.Resize(fyne.NewSize(760, 640))

	home, _ := os.UserHomeDir()
	a.saveDir = filepath.Join(home, "Downloads")
	_ = os.MkdirAll(a.saveDir, 0o755)

	a.build()
	a.win.ShowAndRun()
}

// ---------------------------------------------------------------- 构建界面

func (a *App) build() {
	tabs := container.NewAppTabs(
		container.NewTabItemWithIcon("发送", theme.UploadIcon(), a.buildSendTab()),
		container.NewTabItemWithIcon("接收", theme.DownloadIcon(), a.buildRecvTab()),
	)
	tabs.SetTabLocation(container.TabLocationTop)

	head := container.NewHBox(
		canvas.NewText("局域网互传", color.NRGBA{R: 0, G: 0, B: 0, A: 255}),
		layout.NewSpacer(),
		a.ipChip(),
	)

	a.logBox = widget.NewMultiLineEntry()
	a.logBox.Wrapping = fyne.TextWrapWord
	a.logBox.SetPlaceHolder("日志会显示在这里")
	logScroll := container.NewScroll(a.logBox)
	logScroll.SetMinSize(fyne.NewSize(720, 110))

	footer := canvas.NewText("端口 "+fmt.Sprint(proto.Port)+" · 双方需在同一局域网", gray)
	footer.Color = gray

	content := container.NewBorder(
		container.NewVBox(head, widget.NewSeparator()),
		container.NewVBox(logScroll, footer),
		nil, nil,
		tabs,
	)
	a.win.SetContent(content)
}

func (a *App) ipChip() *widget.Button {
	btn := widget.NewButtonWithIcon(primaryIP(), theme.ContentCopyIcon(), nil)
	btn.OnTapped = func() {
		ip := primaryIP()
		a.fyneApp.Clipboard().SetContent(ip)
		a.toast("已复制 IP：" + ip)
	}
	btn.Importance = widget.LowImportance
	return btn
}

func (a *App) buildSendTab() fyne.CanvasObject {
	// 拖拽区
	a.filesBox = container.NewVBox()
	a.totalLabel = widget.NewLabel("尚未选择文件")
	a.totalLabel.Alignment = fyne.TextAlignCenter

	pickBtn := widget.NewButtonWithIcon("选择文件或文件夹", theme.FolderOpenIcon(), func() {
		if a.isBusy() {
			return
		}
		fd := dialog.NewFolderOpen(func(uri fyne.ListableURI, err error) {
			if err != nil || uri == nil {
				return
			}
			a.addPaths([]string{uri.Path()})
		}, a.win)
		fd.Show()
	})

	pickFileBtn := widget.NewButtonWithIcon("选择文件", theme.FileIcon(), func() {
		if a.isBusy() {
			return
		}
		fd := dialog.NewFileOpen(func(rc fyne.URIReadCloser, err error) {
			if err != nil || rc == nil {
				return
			}
			p := rc.URI().Path()
			rc.Close()
			a.addPaths([]string{p})
		}, a.win)
		fd.Show()
	})

	clearBtn := widget.NewButton("清空", func() {
		if a.isBusy() {
			return
		}
		a.mu.Lock()
		a.sendFiles = nil
		a.mu.Unlock()
		a.refreshFiles()
	})

	dropArea := container.NewVBox(
		container.NewCenter(canvas.NewText("把文件或文件夹拖到这里", color.NRGBA{R: 90, G: 90, B: 90, A: 255})),
		container.NewCenter(container.NewHBox(pickFileBtn, pickBtn, clearBtn)),
		container.NewCenter(a.totalLabel),
	)

	filesScroll := container.NewScroll(a.filesBox)
	filesScroll.SetMinSize(fyne.NewSize(720, 130))

	// IP 行
	a.ipEntry = widget.NewEntry()
	a.ipEntry.SetPlaceHolder("对方 IP，例如 192.168.1.8")
	a.ipEntry.SetText(primaryIPHint())
	ipRow := container.NewBorder(nil, nil,
		widget.NewLabel("对方 IP"),
		nil, a.ipEntry)

	// 进度
	a.sendBar = widget.NewProgressBar()
	a.speedLabel = widget.NewLabel("")
	a.speedLabel.Alignment = fyne.TextAlignCenter
	prog := container.NewVBox(a.sendBar, a.speedLabel)

	a.sendBtn = widget.NewButtonWithIcon("开始发送", theme.MailSendIcon(), a.startSend)
	a.sendBtn.Importance = widget.HighImportance

	actionRow := container.NewHBox(
		widget.NewLabel("提示：对方需先在「接收」页开始监听"),
		layout.NewSpacer(),
		a.sendBtn,
	)

	body := container.NewVBox(
		dropArea,
		filesScroll,
		ipRow,
		prog,
		actionRow,
	)
	return container.NewPadded(body)
}

func (a *App) buildRecvTab() fyne.CanvasObject {
	a.listenLbl = widget.NewLabel("接收服务未开启")
	a.listenLbl.Alignment = fyne.TextAlignCenter

	a.listenBtn = widget.NewButtonWithIcon("开始监听", theme.MediaPlayIcon(), a.toggleListen)
	a.listenBtn.Importance = widget.HighImportance

	copyBtn := widget.NewButtonWithIcon("复制 IP", theme.ContentCopyIcon(), func() {
		ip := primaryIP()
		a.fyneApp.Clipboard().SetContent(ip)
		a.toast("已复制 IP：" + ip)
	})

	hint := canvas.NewText("点「开始监听」后，把本机 IP 告诉发送方", gray)
	hint.Color = gray

	listenCard := container.NewVBox(
		container.NewCenter(canvas.NewText("等待对方发送…", color.NRGBA{R: 0, G: 0, B: 0, A: 255})),
		container.NewCenter(a.listenLbl),
		container.NewCenter(container.NewHBox(a.listenBtn, copyBtn)),
		container.NewCenter(hint),
	)

	// 保存目录
	a.saveLabel = widget.NewLabel(a.saveDir)
	a.saveLabel.Truncation = fyne.TextTruncateEllipsis
	changeDir := widget.NewButtonWithIcon("更改…", theme.FolderIcon(), func() {
		if a.isBusy() {
			return
		}
		fd := dialog.NewFolderOpen(func(uri fyne.ListableURI, err error) {
			if err != nil || uri == nil {
				return
			}
			a.saveDir = uri.Path()
			a.saveLabel.SetText(a.saveDir)
		}, a.win)
		fd.Show()
	})
	openDir := widget.NewButtonWithIcon("", theme.FolderOpenIcon(), func() {
		openPath(a.saveDir)
	})
	dirRow := container.NewBorder(nil, nil,
		widget.NewLabel("保存到"),
		container.NewHBox(changeDir, openDir),
		a.saveLabel)

	a.recvBar = widget.NewProgressBar()
	a.recvSpeed = widget.NewLabel("")
	a.recvSpeed.Alignment = fyne.TextAlignCenter
	recvProg := container.NewVBox(a.recvBar, a.recvSpeed)

	body := container.NewVBox(
		widget.NewSeparator(),
		listenCard,
		widget.NewSeparator(),
		dirRow,
		recvProg,
		layout.NewSpacer(),
	)
	return container.NewPadded(body)
}

// ---------------------------------------------------------------- 发送流程

func (a *App) addPaths(paths []string) {
	a.mu.Lock()
	for _, p := range paths {
		dup := false
		for _, q := range a.sendFiles {
			if q == p {
				dup = true
				break
			}
		}
		if !dup {
			a.sendFiles = append(a.sendFiles, p)
		}
	}
	a.mu.Unlock()
	a.refreshFiles()
}

func (a *App) refreshFiles() {
	a.mu.Lock()
	paths := append([]string(nil), a.sendFiles...)
	a.mu.Unlock()

	a.filesBox.RemoveAll()
	if len(paths) == 0 {
		a.totalLabel.SetText("尚未选择文件")
		a.filesBox.Refresh()
		return
	}
	var total int64
	count := 0
	for _, p := range paths {
		items, err := proto.Expand([]string{p})
		if err != nil {
			continue
		}
		var sz int64
		for _, it := range items {
			sz += it.Size
		}
		count++
		total += sz
		name := filepath.Base(p)
		row := container.NewBorder(nil, nil,
			widget.NewIcon(theme.DocumentIcon()),
			widget.NewLabel(proto.HumanSize(sz)),
			widget.NewLabel(name))
		a.filesBox.Add(row)
	}
	a.totalLabel.SetText(fmt.Sprintf("共 %d 项 · %s", count, proto.HumanSize(total)))
	a.filesBox.Refresh()
}

func (a *App) startSend() {
	if a.isBusy() {
		return
	}
	a.mu.Lock()
	paths := append([]string(nil), a.sendFiles...)
	a.mu.Unlock()
	if len(paths) == 0 {
		a.toast("请先选择要发送的文件")
		return
	}
	ip := strings.TrimSpace(a.ipEntry.Text)
	if ip == "" {
		a.toast("请填写对方 IP")
		return
	}

	items, err := proto.Expand(paths)
	if err != nil {
		a.toast("读取文件失败：" + err.Error())
		return
	}
	a.setBusy(true)
	a.sendBtn.Disable()
	a.sendBtn.SetText("发送中…")
	a.sendBar.SetValue(0)

	go func() {
		defer func() {
			a.setBusy(false)
			a.sendBtn.Enable()
			a.sendBtn.SetText("开始发送")
		}()
		conn, err := proto.Dial(ip, proto.Port, 10*time.Second)
		if err != nil {
			a.errDialog("连接失败", err)
			return
		}
		defer conn.Close()
		logger := proto.NewLogger(func(s string) { a.appendLog(s) })
		s := proto.NewSender(conn, items, logger, func(st proto.Stats) {
			a.updateProgress(a.sendBar, a.speedLabel, st, "发送")
		})
		if err := s.Run(nil); err != nil {
			a.errDialog("发送失败", err)
			return
		}
		a.toast("发送完成 ✅")
		a.fyneApp.SendNotification(&fyne.Notification{Title: "局域网互传", Content: "发送完成"})
	}()
}

// ---------------------------------------------------------------- 接收流程

func (a *App) toggleListen() {
	if a.isBusy() {
		a.toast("正在传输中，结束后再操作")
		return
	}
	if a.listening {
		a.stopListen()
		return
	}
	ln, err := net.Listen("tcp", fmt.Sprintf(":%d", proto.Port))
	if err != nil {
		a.toast("无法监听端口 " + fmt.Sprint(proto.Port) + "：" + err.Error())
		return
	}
	a.listener = ln
	a.listening = true
	a.listenBtn.SetText("停止监听")
	a.listenLbl.SetText("正在等待对方发送…")
	a.appendLog("开始监听 " + primaryIP() + ":" + fmt.Sprint(proto.Port))

	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			if a.isBusy() {
				c.Close()
				a.appendLog("已有传输在进行，拒绝新连接")
				continue
			}
			a.handleConn(c)
		}
	}()
}

func (a *App) stopListen() {
	if a.listener != nil {
		_ = a.listener.Close()
		a.listener = nil
	}
	a.listening = false
	a.listenBtn.SetText("开始监听")
	a.listenLbl.SetText("接收服务未开启")
	a.appendLog("已停止监听")
}

func (a *App) handleConn(c net.Conn) {
	a.setBusy(true)
	a.recvBar.SetValue(0)
	conn, err := proto.NewConn(c)
	if err != nil {
		c.Close()
		a.setBusy(false)
		return
	}
	go func() {
		defer func() {
			conn.Close()
			a.setBusy(false)
		}()
		dir := a.saveDir
		logger := proto.NewLogger(func(s string) { a.appendLog(s) })
		rv := proto.NewReceiver(conn, dir, logger,
			func(st proto.Stats) { a.updateProgress(a.recvBar, a.recvSpeed, st, "接收") },
			func(rs []proto.RemoteFile) []int {
				return a.confirmOffer(rs)
			})
		if err := rv.Run(nil); err != nil {
			a.errDialog("接收失败", err)
			return
		}
		a.toast("接收完成 ✅ 已存到 " + filepath.Base(dir))
		a.fyneApp.SendNotification(&fyne.Notification{Title: "局域网互传", Content: "接收完成"})
	}()
}

// confirmOffer 弹窗让用户选择接收哪些文件，阻塞直到用户确认。
func (a *App) confirmOffer(rs []proto.RemoteFile) []int {
	var total int64
	for _, r := range rs {
		total += r.Size
	}
	list := widget.NewList(
		func() int { return len(rs) },
		func() fyne.CanvasObject { return widget.NewLabel("") },
		func(i widget.ListItemID, o fyne.CanvasObject) {
			r := rs[i]
			kind := "文件"
			if r.IsDir {
				kind = "目录"
			}
			o.(*widget.Label).SetText(fmt.Sprintf("%s  ·  %s  %s", r.RelPath, kind, proto.HumanSize(r.Size)))
		},
	)
	list.Resize(fyne.NewSize(520, 240))

	result := make(chan []int, 1)
	d := dialog.NewCustomConfirm(
		fmt.Sprintf("对方要发送 %d 项（共 %s）", len(rs), proto.HumanSize(total)),
		"全部接收", "拒绝",
		container.NewScroll(list),
		func(ok bool) {
			if ok {
				result <- nil // nil 表示全部
			} else {
				result <- []int{}
			}
		}, a.win)
	d.Resize(fyne.NewSize(560, 360))
	d.Show()
	return <-result
}

// ---------------------------------------------------------------- 状态

func (a *App) isBusy() bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.busy
}

func (a *App) setBusy(v bool) {
	a.mu.Lock()
	a.busy = v
	a.mu.Unlock()
}

func (a *App) updateProgress(bar *widget.ProgressBar, lbl *widget.Label, st proto.Stats, prefix string) {
	if st.Total <= 0 {
		return
	}
	frac := float64(st.Bytes) / float64(st.Total)
	if frac > 1 {
		frac = 1
	}
	bar.SetValue(frac)
	txt := fmt.Sprintf("%s %s / %s · %s",
		proto.HumanSize(st.Bytes), "", proto.HumanSize(st.Total), proto.HumanSpeed(st.Speed))
	if st.ETA > 0 && !st.Done {
		txt += " · 剩余 " + proto.HumanDuration(st.ETA)
	}
	if st.Done {
		txt = "完成 · " + proto.HumanSize(st.Total)
	}
	lbl.SetText(strings.ReplaceAll(txt, " / ", "/"))
}

func (a *App) appendLog(s string) {
	fyne.Do(func() {
		a.mu.Lock()
		a.logLines = append(a.logLines, s)
		if len(a.logLines) > 300 {
			a.logLines = a.logLines[len(a.logLines)-300:]
		}
		text := strings.Join(a.logLines, "\n")
		a.mu.Unlock()
		a.logBox.SetText(text)
		a.logBox.CursorRow = len(a.logLines)
	})
}

func (a *App) toast(msg string) {
	fyne.Do(func() {
		d := dialog.NewInformation("提示", msg, a.win)
		d.Show()
	})
}

func (a *App) errDialog(title string, err error) {
	a.appendLog("⚠️ " + err.Error())
	fyne.Do(func() {
		dialog.ShowError(fmt.Errorf("%s\n\n%s", title, err.Error()), a.win)
	})
}

// ---------------------------------------------------------------- 工具

// primaryIP 返回本机用于局域网通信的 IPv4。
func primaryIP() string {
	ips := localIPv4()
	if len(ips) == 0 {
		return "未连接网络"
	}
	for _, ip := range ips {
		if strings.HasPrefix(ip, "192.168.") {
			return ip
		}
	}
	for _, ip := range ips {
		if strings.HasPrefix(ip, "10.") || strings.HasPrefix(ip, "172.") {
			return ip
		}
	}
	return ips[0]
}

func primaryIPHint() string {
	ip := primaryIP()
	if ip == "未连接网络" {
		return ""
	}
	return ip
}

func localIPv4() []string {
	var out []string
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return out
	}
	for _, a := range addrs {
		ipn, ok := a.(*net.IPNet)
		if !ok || ipn.IP.To4() == nil || ipn.IP.IsLoopback() {
			continue
		}
		ip := ipn.IP.String()
		if strings.HasPrefix(ip, "169.254.") {
			continue
		}
		out = append(out, ip)
	}
	return out
}

func openPath(p string) {
	// Windows 用 explorer，其他平台用对应命令。
	_ = storage.NewFileURI(p)
	startProcess(p)
}

func init() {
	// 让 Fyne 的日志更安静
	log.SetFlags(0)
	_ = storage.NewFileURI
}
