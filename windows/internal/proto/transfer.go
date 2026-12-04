package proto

import (
	"bufio"
	"crypto/rand"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

// ---------------------------------------------------------------- 数据模型

// FileItem 一个待发送条目。目录本身也会作为一条（用于在接收端建目录）。
type FileItem struct {
	Path      string    // 本地绝对路径
	RelPath   string    // 相对路径，用 / 分隔
	IsDir     bool
	Size      int64
	Modified  time.Time
}

// RemoteFile 接收方看到的远端条目。
type RemoteFile struct {
	RelPath  string
	IsDir    bool
	Size     int64
	Modified time.Time
}

// Stats 传输进度快照。
type Stats struct {
	Bytes     int64
	Total     int64
	Current   string
	Speed     float64
	ETA       time.Duration
	Done      bool
}

// ProgressFunc 进度回调，可能从任意 goroutine 调用。
type ProgressFunc func(Stats)

// ---------------------------------------------------------------- 展开文件

// Expand 把用户选择的文件/目录展开成扁平列表。
// 目录自身作为一条（保留空目录），内部文件逐条列出并带相对路径。
func Expand(paths []string) ([]FileItem, error) {
	var out []FileItem
	seen := make(map[string]bool)

	var add func(p, rel string) error
	add = func(p, rel string) error {
		if rel == "" || seen[rel] {
			return nil
		}
		fi, err := os.Stat(p)
		if err != nil {
			return err
		}
		seen[rel] = true
		out = append(out, FileItem{
			Path:     p,
			RelPath:  rel,
			IsDir:    fi.IsDir(),
			Size:     map[bool]int64{true: 0, false: fi.Size()}[fi.IsDir()],
			Modified: fi.ModTime(),
		})
		return nil
	}

	for _, root := range paths {
		root = filepath.Clean(root)
		name := filepath.Base(root)
		if name == "" || name == "." || name == string(filepath.Separator) {
			name = "未命名"
		}
		if err := add(root, name); err != nil {
			return nil, err
		}
		fi, err := os.Stat(root)
		if err != nil || !fi.IsDir() {
			continue
		}
		// 广度优先展开
		type pair struct{ dir, prefix string }
		stack := []pair{{root, name}}
		for len(stack) > 0 {
			cur := stack[len(stack)-1]
			stack = stack[:len(stack)-1]
			entries, err := os.ReadDir(cur.dir)
			if err != nil {
				continue
			}
			names := make([]string, 0, len(entries))
			for _, e := range entries {
				names = append(names, e.Name())
			}
			sort.Strings(names)
			for _, n := range names {
				if n == ".DS_Store" || n == "Thumbs.db" || n == "desktop.ini" {
					continue
				}
				full := filepath.Join(cur.dir, n)
				rel := cur.prefix + "/" + n
				if err := add(full, rel); err != nil {
					continue
				}
				if fi, err := os.Stat(full); err == nil && fi.IsDir() {
					stack = append(stack, pair{full, rel})
				}
			}
		}
	}
	return out, nil
}

// SafeName 清洗单个路径段，去掉非法字符与 .. 越级。
func SafeName(s string) string {
	bad := `/\:*?"<>|` + "\x00"
	r := strings.NewReplacer()
	for _, c := range bad {
		r = strings.NewReplacer(string(c), "_")
	}
	s = r.Replace(s)
	s = strings.ReplaceAll(s, "..", "_")
	if s == "" || s == "." {
		return "未命名"
	}
	return s
}

// SafeRelPath 把相对路径逐段清洗后重组，用于拼接目标路径。
func SafeRelPath(rel string) ([]string, string) {
	parts := strings.Split(rel, "/")
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		if p == "" || p == "." {
			continue
		}
		out = append(out, SafeName(p))
	}
	return out, strings.Join(out, "/")
}

// ---------------------------------------------------------------- 日志

// Logger 简单日志收集器。
type Logger struct {
	mu   sync.Mutex
	buf  []string
	sink func(string)
}

func NewLogger(sink func(string)) *Logger { return &Logger{sink: sink} }

func (l *Logger) Logf(format string, a ...any) {
	line := fmt.Sprintf(format, a...)
	msg := time.Now().Format("15:04:05") + "  " + line
	l.mu.Lock()
	l.buf = append(l.buf, msg)
	if len(l.buf) > 500 {
		l.buf = l.buf[len(l.buf)-500:]
	}
	sink := l.sink
	l.mu.Unlock()
	if sink != nil {
		sink(msg)
	}
}

// ---------------------------------------------------------------- 发送端

// Sender 连接对端并发送文件。
type Sender struct {
	conn     *Conn
	files    []FileItem
	log      *Logger
	progress ProgressFunc
	onOffer  func([]RemoteFile) []int // 可选：不需要，发送方不选

	mu      sync.Mutex
	stats   Stats
	current int64 // 已完成文件的字节数
	samples []sample
	cancel  func() bool
}

type sample struct {
	t time.Time
	b int64
}

// NewSender 构造发送端。
func NewSender(conn *Conn, files []FileItem, log *Logger, progress ProgressFunc) *Sender {
	var total int64
	for _, f := range files {
		total += f.Size
	}
	return &Sender{conn: conn, files: files, log: log, progress: progress,
		stats: Stats{Total: total}}
}

// Run 执行完整发送流程。cancel 为 nil 时不可中断。
func (s *Sender) Run(cancel func() bool) error {
	// 1) 握手
	w := NewWriter()
	w.U32(uint32(Version))
	w.String(hostname())
	if err := s.conn.SendPlain(MsgHello, w.Body()); err != nil {
		return err
	}
	t, body, err := s.conn.RecvPlain()
	if err != nil {
		return err
	}
	if t != MsgHelloAck {
		return fmt.Errorf("%w: 期望握手应答，收到 %s", ErrProtocol, t)
	}
	r := NewReader(body)
	ver, err := r.U32()
	if err != nil {
		return err
	}
	remoteName, err := r.String()
	if err != nil {
		return err
	}
	if ver != uint32(Version) {
		return fmt.Errorf("对方版本 v%d 与本机 v%d 不一致", ver, Version)
	}
	// Mac 端 helloAck: u32 version + string name + bytes[32] key
	rawKey, err := r.Bytes(32)
	if err != nil {
		return fmt.Errorf("握手应答缺少密钥: %w", err)
	}
	if err := s.conn.SetKey(rawKey); err != nil {
		return err
	}
	s.log.Logf("已连接：%s", remoteName)

	// 2) 发送清单
	w = NewWriter()
	w.U32(uint32(len(s.files)))
	for _, f := range s.files {
		w.String(f.RelPath)
		w.Bool(f.IsDir)
		w.U64(uint64(max64(f.Size, 0)))
		var ts int64
		if !f.Modified.IsZero() {
			ts = f.Modified.Unix()
		}
		w.U64(uint64(ts))
	}
	if err := s.conn.Send(MsgOffer, w.Body()); err != nil {
		return err
	}

	t, body, err = s.conn.Recv()
	if err != nil {
		return err
	}
	if t != MsgAccept {
		return fmt.Errorf("%w: 期望接受清单，收到 %s", ErrProtocol, t)
	}
	r = NewReader(body)
	n, err := r.U32()
	if err != nil {
		return err
	}
	var chosen []int
	for i := uint32(0); i < n; i++ {
		idx, err := r.U32()
		if err != nil {
			return err
		}
		if int(idx) < len(s.files) {
			chosen = append(chosen, int(idx))
		}
	}
	sort.Ints(chosen)
	if len(chosen) == 0 {
		s.log.Logf("对方没有选择任何文件")
		return s.conn.Send(MsgEnd, nil)
	}
	s.log.Logf("对方选择接收 %d 项", len(chosen))

	// 3) 逐个发送
	finished := int64(0)
	for i, idx := range chosen {
		if cancel != nil && cancel() {
			return ErrClosed
		}
		f := s.files[idx]
		if err := s.sendOne(f, i+1, len(chosen)); err != nil {
			return err
		}
		finished += f.Size
		s.mu.Lock()
		s.current = finished
		s.mu.Unlock()
	}

	if err := s.conn.Send(MsgEnd, nil); err != nil {
		return err
	}
	t, _, err = s.conn.Recv()
	if err != nil {
		return err
	}
	if t != MsgDone {
		return fmt.Errorf("%w: 期望完成确认，收到 %s", ErrProtocol, t)
	}
	s.mu.Lock()
	s.stats.Bytes = s.stats.Total
	s.stats.Done = true
	s.stats.Speed = 0
	s.mu.Unlock()
	s.emit()
	s.log.Logf("全部发送完成")
	return nil
}

func (s *Sender) sendOne(f FileItem, idx, total int) error {
	w := NewWriter()
	w.String(f.RelPath)
	w.Bool(f.IsDir)
	w.U64(uint64(max64(f.Size, 0)))
	if err := s.conn.Send(MsgFileStart, w.Body()); err != nil {
		return err
	}

	t, body, err := s.conn.Recv()
	if err != nil {
		return err
	}
	if t != MsgResume {
		return fmt.Errorf("%w: 期望续传位置，收到 %s", ErrProtocol, t)
	}
	r := NewReader(body)
	offset, err := r.U64()
	if err != nil {
		return err
	}
	if int64(offset) > f.Size {
		offset = 0
	}

	s.mu.Lock()
	s.stats.Current = fmt.Sprintf("%d/%d %s", idx, total, f.RelPath)
	s.stats.Bytes = s.current + int64(offset)
	s.mu.Unlock()
	s.resetMeter()
	s.emit()

	if f.IsDir {
		return s.conn.Send(MsgFileEnd, nil)
	}
	if offset > 0 {
		s.log.Logf("→ %s：从 %s 续传", f.RelPath, HumanSize(int64(offset)))
	} else {
		s.log.Logf("→ %s（%s）", f.RelPath, HumanSize(f.Size))
	}

	fh, err := os.Open(f.Path)
	if err != nil {
		return fmt.Errorf("打不开 %s: %w", f.RelPath, err)
	}
	defer fh.Close()
	if _, err := fh.Seek(int64(offset), io.SeekStart); err != nil {
		return fmt.Errorf("定位失败: %w", err)
	}

	sent := int64(offset)
	br := bufio.NewReaderSize(fh, ChunkSize)
	buf := make([]byte, ChunkSize)
	for sent < f.Size {
		want := int64(min64(int64(ChunkSize), f.Size-sent))
		n, err := io.ReadFull(br, buf[:want])
		if err != nil && err != io.ErrUnexpectedEOF && err != io.EOF {
			return fmt.Errorf("读取 %s 失败: %w", f.RelPath, err)
		}
		if n == 0 {
			break
		}
		if err := s.conn.SendChunk(buf[:n]); err != nil {
			return err
		}
		sent += int64(n)
		s.mu.Lock()
		s.stats.Bytes = s.current + sent
		s.mu.Unlock()
		s.emit()
	}
	if err := s.conn.Send(MsgFileEnd, nil); err != nil {
		return err
	}
	s.mu.Lock()
	s.current += f.Size
	s.mu.Unlock()
	s.log.Logf("✓ %s", f.RelPath)
	return nil
}

func (s *Sender) resetMeter() {
	s.mu.Lock()
	s.samples = nil
	s.mu.Unlock()
}

func (s *Sender) emit() {
	if s.progress == nil {
		return
	}
	s.mu.Lock()
	now := time.Now()
	s.samples = append(s.samples, sample{now, s.stats.Bytes})
	cutoff := now.Add(-3 * time.Second)
	i := 0
	for i < len(s.samples) && s.samples[i].t.Before(cutoff) {
		i++
	}
	if i > 0 {
		s.samples = s.samples[i:]
	}
	var sp float64
	if len(s.samples) >= 2 {
		first, last := s.samples[0], s.samples[len(s.samples)-1]
		if dt := last.t.Sub(first.t).Seconds(); dt > 0.3 {
			sp = float64(last.b-first.b) / dt
		}
	}
	s.stats.Speed = sp
	if sp > 0 && s.stats.Total > s.stats.Bytes {
		s.stats.ETA = time.Duration(float64(s.stats.Total-s.stats.Bytes)/sp) * time.Second
	} else {
		s.stats.ETA = 0
	}
	st := s.stats
	s.mu.Unlock()
	s.progress(st)
}

// ---------------------------------------------------------------- 接收端

// Receiver 监听/接受连接并接收文件。
type Receiver struct {
	conn     *Conn
	saveDir  string
	log      *Logger
	progress ProgressFunc
	onOffer  func([]RemoteFile) []int

	mu      sync.Mutex
	stats   Stats
	samples []sample
	base    int64
}

// NewReceiver 构造接收端。onOffer 返回要接收的索引列表。
func NewReceiver(conn *Conn, saveDir string, log *Logger,
	progress ProgressFunc, onOffer func([]RemoteFile) []int) *Receiver {
	return &Receiver{conn: conn, saveDir: saveDir, log: log,
		progress: progress, onOffer: onOffer}
}

// Run 执行接收流程。
func (rv *Receiver) Run(cancel func() bool) error {
	// 1) 握手
	t, body, err := rv.conn.RecvPlain()
	if err != nil {
		return err
	}
	if t != MsgHello {
		return fmt.Errorf("%w: 对方未按协议握手（收到 %s）", ErrProtocol, t)
	}
	r := NewReader(body)
	ver, err := r.U32()
	if err != nil {
		return err
	}
	remoteName, err := r.String()
	if err != nil {
		return err
	}
	if ver != uint32(Version) {
		w := NewWriter()
		w.String(fmt.Sprintf("版本不一致：对方 v%d，本机 v%d", ver, Version))
		_ = rv.conn.SendPlain(MsgError, w.Body())
		return fmt.Errorf("对方版本 v%d 与本机 v%d 不一致", ver, Version)
	}

	// 生成会话密钥并下发
	key := make([]byte, 32)
	if _, err := rand.Read(key); err != nil {
		return err
	}
	w := NewWriter()
	w.U32(uint32(Version))
	w.String(hostname())
	w.Bytes(key)
	if err := rv.conn.SendPlain(MsgHelloAck, w.Body()); err != nil {
		return err
	}
	if err := rv.conn.SetKey(key); err != nil {
		return err
	}
	rv.log.Logf("%s 已连接", remoteName)

	// 2) 接收清单
	t, body, err = rv.conn.Recv()
	if err != nil {
		return err
	}
	if t != MsgOffer {
		return fmt.Errorf("%w: 期望文件清单，收到 %s", ErrProtocol, t)
	}
	r = NewReader(body)
	cnt, err := r.U32()
	if err != nil {
		return err
	}
	if cnt > 200000 {
		return fmt.Errorf("%w: 清单条数异常 %d", ErrProtocol, cnt)
	}
	remote := make([]RemoteFile, 0, cnt)
	for i := uint32(0); i < cnt; i++ {
		name, err := r.String()
		if err != nil {
			return err
		}
		isDir, err := r.Bool()
		if err != nil {
			return err
		}
		size, err := r.U64()
		if err != nil {
			return err
		}
		ts, err := r.U64()
		if err != nil {
			return err
		}
		var mod time.Time
		if ts > 0 {
			mod = time.Unix(int64(ts), 0)
		}
		remote = append(remote, RemoteFile{
			RelPath: name, IsDir: isDir, Size: int64(size), Modified: mod,
		})
	}

	var chosen []int
	if rv.onOffer != nil {
		chosen = rv.onOffer(remote)
	}
	if chosen == nil {
		chosen = make([]int, len(remote))
		for i := range remote {
			chosen[i] = i
		}
	}
	w = NewWriter()
	w.U32(uint32(len(chosen)))
	for _, i := range chosen {
		w.U32(uint32(i))
	}
	if err := rv.conn.Send(MsgAccept, w.Body()); err != nil {
		return err
	}
	if len(chosen) == 0 {
		rv.log.Logf("未选择任何文件，结束")
		return nil
	}

	var total int64
	for _, i := range chosen {
		if i < len(remote) && !remote[i].IsDir {
			total += remote[i].Size
		}
	}
	rv.mu.Lock()
	rv.stats.Total = total
	rv.mu.Unlock()

	if err := os.MkdirAll(rv.saveDir, 0o755); err != nil {
		return fmt.Errorf("无法创建保存目录: %w", err)
	}
	rv.log.Logf("开始接收 %d 项，保存到 %s", len(chosen), rv.saveDir)

	// 3) 逐个接收
	count := 0
	for {
		if cancel != nil && cancel() {
			return ErrClosed
		}
		t, body, err := rv.conn.RecvAny()
		if err != nil {
			return err
		}
		if t == MsgEnd {
			break
		}
		if t != MsgFileStart {
			return fmt.Errorf("%w: 期望文件开始，收到 %s", ErrProtocol, t)
		}
		r := NewReader(body)
		name, err := r.String()
		if err != nil {
			return err
		}
		isDir, err := r.Bool()
		if err != nil {
			return err
		}
		size, err := r.U64()
		if err != nil {
			return err
		}
		if err := rv.receiveOne(name, isDir, int64(size)); err != nil {
			return err
		}
		count++
	}

	if err := rv.conn.Send(MsgDone, nil); err != nil {
		return err
	}
	rv.mu.Lock()
	rv.stats.Bytes = rv.stats.Total
	rv.stats.Done = true
	rv.stats.Speed = 0
	rv.mu.Unlock()
	rv.emit()
	rv.log.Logf("接收完成，共 %d 项", count)
	return nil
}

func (rv *Receiver) receiveOne(name string, isDir bool, size int64) error {
	parts, rel := SafeRelPath(name)
	if len(parts) == 0 {
		return fmt.Errorf("%w: 文件名无效", ErrProtocol)
	}
	dest := filepath.Join(append([]string{rv.saveDir}, parts...)...)
	parent := filepath.Dir(dest)

	if isDir {
		_ = os.MkdirAll(dest, 0o755)
		if err := rv.conn.Send(MsgResume, u64body(0)); err != nil {
			return err
		}
		t, _, err := rv.conn.RecvAny()
		if err != nil {
			return err
		}
		if t != MsgFileEnd {
			return fmt.Errorf("%w: 期望目录结束，收到 %s", ErrProtocol, t)
		}
		rv.log.Logf("📁 %s", rel)
		return nil
	}

	if err := os.MkdirAll(parent, 0o755); err != nil {
		return fmt.Errorf("无法创建目录 %s: %w", parent, err)
	}

	// 已完整存在则跳过
	if fi, err := os.Stat(dest); err == nil && fi.Size() == size {
		rv.log.Logf("⏭ %s 已存在且大小一致，跳过", rel)
		if err := rv.conn.Send(MsgResume, u64body(uint64(size))); err != nil {
			return err
		}
		t, _, err := rv.conn.RecvAny()
		if err != nil {
			return err
		}
		if t != MsgFileEnd {
			return fmt.Errorf("%w: 期望文件结束", ErrProtocol)
		}
		rv.mu.Lock()
		rv.base += size
		rv.stats.Bytes = rv.base
		rv.mu.Unlock()
		rv.emit()
		return nil
	}

	part := filepath.Join(parent, "."+parts[len(parts)-1]+".part")
	var offset int64
	if fi, err := os.Stat(part); err == nil {
		offset = fi.Size()
	}
	if offset > size {
		offset = 0
	}
	if offset == size && size > 0 {
		_ = os.Remove(part)
		offset = 0
	}

	if err := rv.conn.Send(MsgResume, u64body(uint64(offset))); err != nil {
		return err
	}

	rv.mu.Lock()
	rv.stats.Current = rel
	rv.stats.Bytes = rv.base + offset
	rv.samples = nil
	rv.mu.Unlock()
	rv.emit()
	if offset > 0 {
		rv.log.Logf("↓ %s 从 %s 续传（共 %s）", rel, HumanSize(offset), HumanSize(size))
	} else {
		rv.log.Logf("↓ %s（%s）", rel, HumanSize(size))
	}

	fh, err := os.OpenFile(part, os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return fmt.Errorf("无法写入 %s: %w", part, err)
	}
	defer fh.Close()
	if _, err := fh.Seek(offset, io.SeekStart); err != nil {
		return err
	}

	written := offset
	bw := bufio.NewWriterSize(fh, ChunkSize)
	for {
		t, payload, err := rv.conn.RecvAny()
		if err != nil {
			return err
		}
		if t == MsgFileEnd {
			break
		}
		if t != MsgChunk {
			return fmt.Errorf("%w: 期望数据块，收到 %s", ErrProtocol, t)
		}
		if _, err := bw.Write(payload); err != nil {
			return fmt.Errorf("写入失败: %w", err)
		}
		written += int64(len(payload))
		rv.mu.Lock()
		rv.stats.Bytes = rv.base + written
		rv.mu.Unlock()
		rv.emit()
	}
	if err := bw.Flush(); err != nil {
		return err
	}
	if err := fh.Sync(); err != nil {
		return err
	}
	_ = fh.Close()

	if written != size {
		return fmt.Errorf("%w: %s 接收 %d 字节，与声明 %d 不符", ErrProtocol, rel, written, size)
	}

	// 完成后改名，保证「存在即完整」
	_ = os.Remove(dest)
	if err := os.Rename(part, dest); err != nil {
		return fmt.Errorf("完成改名失败: %w", err)
	}
	rv.mu.Lock()
	rv.base += size
	rv.stats.Bytes = rv.base
	rv.mu.Unlock()
	rv.emit()
	rv.log.Logf("✓ %s", rel)
	return nil
}

func (rv *Receiver) emit() {
	if rv.progress == nil {
		return
	}
	rv.mu.Lock()
	now := time.Now()
	rv.samples = append(rv.samples, sample{now, rv.stats.Bytes})
	cutoff := now.Add(-3 * time.Second)
	i := 0
	for i < len(rv.samples) && rv.samples[i].t.Before(cutoff) {
		i++
	}
	if i > 0 {
		rv.samples = rv.samples[i:]
	}
	var sp float64
	if len(rv.samples) >= 2 {
		first, last := rv.samples[0], rv.samples[len(rv.samples)-1]
		if dt := last.t.Sub(first.t).Seconds(); dt > 0.3 {
			sp = float64(last.b-first.b) / dt
		}
	}
	rv.stats.Speed = sp
	if sp > 0 && rv.stats.Total > rv.stats.Bytes {
		rv.stats.ETA = time.Duration(float64(rv.stats.Total-rv.stats.Bytes)/sp)*time.Second
	} else {
		rv.stats.ETA = 0
	}
	st := rv.stats
	rv.mu.Unlock()
	rv.progress(st)
}

// ---------------------------------------------------------------- 工具

func u64body(v uint64) []byte {
	w := NewWriter()
	w.U64(v)
	return w.Body()
}

func hostname() string {
	h, err := os.Hostname()
	if err != nil || h == "" {
		return "Computer"
	}
	return h
}

func min64(a, b int64) int64 {
	if a < b {
		return a
	}
	return b
}

func max64(a, b int64) int64 {
	if a > b {
		return a
	}
	return b
}

// HumanSize 人类可读的字节数。
func HumanSize(n int64) string {
	units := []string{"B", "KB", "MB", "GB", "TB"}
	v := float64(n)
	i := 0
	for v >= 1024 && i < len(units)-1 {
		v /= 1024
		i++
	}
	if i == 0 {
		return fmt.Sprintf("%.0f %s", v, units[i])
	}
	if v < 10 {
		return fmt.Sprintf("%.2f %s", v, units[i])
	}
	return fmt.Sprintf("%.1f %s", v, units[i])
}

// HumanSpeed 人类可读的速度。
func HumanSpeed(bps float64) string {
	if bps <= 0 {
		return "—"
	}
	return HumanSize(int64(bps)) + "/s"
}

// HumanDuration 人类可读的时长。
func HumanDuration(d time.Duration) string {
	if d <= 0 {
		return "—"
	}
	s := int(d.Seconds())
	if s < 60 {
		return fmt.Sprintf("%d 秒", s)
	}
	m := s / 60
	if m < 60 {
		return fmt.Sprintf("%d 分 %d 秒", m, s%60)
	}
	return fmt.Sprintf("%d 小时 %d 分", m/60, m%60)
}
