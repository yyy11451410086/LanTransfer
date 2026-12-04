// Package proto 实现局域网互传的线协议。
//
// 与 macOS 版（Sources/LANTransfer/Protocol.swift、Conn.swift）完全兼容：
//
//	帧格式：
//	  普通帧：type(1) + len(uint16 LE) + AES-GCM combined(nonce12+密文+tag16)
//	  数据块：type(1) + len(uint16 LE) + AES-GCM combined   （块 1 MiB，密文长度 1048596 需 > uint16）
//	注意：数据块实际也走 uint16 长度，与 Mac 端一致；Mac 端块大小为 1 MiB，
//	      密文 1048596 字节无法放进 uint16。因此 Mac 端对数据块改用 uint32。
//	  这里按 Mac 端实际行为实现：
//	  数据块：type(1) + len(uint32 LE) + combined
//	  其余帧：type(1) + len(uint16 LE) + combined
//
//	握手阶段（hello / helloAck）为明文，接收方生成 32 字节会话密钥随 helloAck 下发。
package proto

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"time"
)

// 协议常量。两端必须一致。
const (
	Port       uint16 = 7777
	Version    uint8  = 1
	ChunkSize         = 1 << 20 // 1 MiB 明文
	MaxFrameLen       = ChunkSize + 64
)

// MsgType 报文类型，取值与 Mac 端 MsgType 一一对应。
type MsgType uint8

const (
	MsgHello     MsgType = 0x01
	MsgHelloAck  MsgType = 0x02
	MsgOffer     MsgType = 0x10
	MsgAccept    MsgType = 0x11
	MsgProceed   MsgType = 0x12
	MsgFileStart MsgType = 0x20
	MsgFileEnd   MsgType = 0x21
	MsgChunk     MsgType = 0x22
	MsgAck       MsgType = 0x30
	MsgResume    MsgType = 0x31
	MsgEnd       MsgType = 0x40
	MsgDone      MsgType = 0x41
	MsgError     MsgType = 0x7F
)

func (t MsgType) String() string {
	switch t {
	case MsgHello:
		return "hello"
	case MsgHelloAck:
		return "helloAck"
	case MsgOffer:
		return "offer"
	case MsgAccept:
		return "accept"
	case MsgProceed:
		return "proceed"
	case MsgFileStart:
		return "fileStart"
	case MsgFileEnd:
		return "fileEnd"
	case MsgChunk:
		return "chunk"
	case MsgAck:
		return "ack"
	case MsgResume:
		return "resume"
	case MsgEnd:
		return "end"
	case MsgDone:
		return "done"
	case MsgError:
		return "error"
	}
	return fmt.Sprintf("msg(0x%02x)", uint8(t))
}

// 常见错误
var (
	ErrClosed     = errors.New("对方已断开连接")
	ErrCrypto     = errors.New("解密校验失败（数据损坏或密钥不匹配）")
	ErrTruncated  = errors.New("数据包不完整")
	ErrProtocol   = errors.New("协议错误")
)

// Rejected 对方明确拒绝时返回。
type Rejected struct{ Reason string }

func (e *Rejected) Error() string { return "对方拒绝：" + e.Reason }

// ---------------------------------------------------------------- 帧编码

// Writer 按协议构建帧体。字符串一律 UTF-8 + uint32 长度前缀。
type Writer struct {
	buf []byte
}

func NewWriter() *Writer { return &Writer{buf: make([]byte, 0, 256)} }

func (w *Writer) U32(v uint32) {
	var b [4]byte
	binary.LittleEndian.PutUint32(b[:], v)
	w.buf = append(w.buf, b[:]...)
}

func (w *Writer) U64(v uint64) {
	var b [8]byte
	binary.LittleEndian.PutUint64(b[:], v)
	w.buf = append(w.buf, b[:]...)
}

func (w *Writer) Bool(v bool) {
	if v {
		w.buf = append(w.buf, 1)
	} else {
		w.buf = append(w.buf, 0)
	}
}

func (w *Writer) String(s string) {
	b := []byte(s)
	w.U32(uint32(len(b)))
	w.buf = append(w.buf, b...)
}

func (w *Writer) Bytes(b []byte) { w.buf = append(w.buf, b...) }

// Body 返回已写入的帧体。
func (w *Writer) Body() []byte { return w.buf }

// Reader 按协议解析帧体。
type Reader struct {
	b []byte
	i int
}

func NewReader(b []byte) *Reader { return &Reader{b: b} }

func (r *Reader) remaining() int { return len(r.b) - r.i }

func (r *Reader) U32() (uint32, error) {
	if r.remaining() < 4 {
		return 0, ErrTruncated
	}
	v := binary.LittleEndian.Uint32(r.b[r.i:])
	r.i += 4
	return v, nil
}

func (r *Reader) U64() (uint64, error) {
	if r.remaining() < 8 {
		return 0, ErrTruncated
	}
	v := binary.LittleEndian.Uint64(r.b[r.i:])
	r.i += 8
	return v, nil
}

func (r *Reader) Bool() (bool, error) {
	if r.remaining() < 1 {
		return false, ErrTruncated
	}
	v := r.b[r.i] != 0
	r.i++
	return v, nil
}

func (r *Reader) String() (string, error) {
	n, err := r.U32()
	if err != nil {
		return "", err
	}
	if int(n) > r.remaining() {
		return "", ErrTruncated
	}
	s := string(r.b[r.i : r.i+int(n)])
	r.i += int(n)
	return s, nil
}

func (r *Reader) Bytes(n int) ([]byte, error) {
	if n < 0 || n > r.remaining() {
		return nil, ErrTruncated
	}
	b := r.b[r.i : r.i+n]
	r.i += n
	return b, nil
}

// ---------------------------------------------------------------- 连接

// Conn 一条已建立的 TCP 连接，负责分帧与加解密。
type Conn struct {
	c   net.Conn
	aead cipher.AEAD
}

// NewConn 用占位密钥创建连接；握手后调用 SetKey 切换到会话密钥。
func NewConn(c net.Conn) (*Conn, error) {
	// 握手阶段用一把随机占位密钥，保证 aead 非 nil。
	placeholder := make([]byte, 32)
	if _, err := rand.Read(placeholder); err != nil {
		return nil, err
	}
	cn := &Conn{c: c}
	if err := cn.SetKey(placeholder); err != nil {
		return nil, err
	}
	if tc, ok := c.(*net.TCPConn); ok {
		_ = tc.SetNoDelay(true)
	}
	return cn, nil
}

// SetKey 切换 AES-GCM 密钥。必须在任何加密帧收发前调用。
func (cn *Conn) SetKey(key []byte) error {
	block, err := aes.NewCipher(key)
	if err != nil {
		return fmt.Errorf("密钥无效: %w", err)
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		return err
	}
	cn.aead = aead
	return nil
}

// Close 关闭连接。
func (cn *Conn) Close() error { return cn.c.Close() }

// SetDeadline 设置读写超时。
func (cn *Conn) SetDeadline(t time.Time) error { return cn.c.SetDeadline(t) }

// RemoteAddr 返回对端地址。
func (cn *Conn) RemoteAddr() string { return cn.c.RemoteAddr().String() }

func (cn *Conn) readN(n int) ([]byte, error) {
	if n < 0 {
		return nil, ErrProtocol
	}
	buf := make([]byte, n)
	if _, err := io.ReadFull(cn.c, buf); err != nil {
		if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) {
			return nil, ErrClosed
		}
		return nil, err
	}
	return buf, nil
}

func (cn *Conn) writeAll(b []byte) error {
	_, err := cn.c.Write(b)
	return err
}

func (cn *Conn) encrypt(plain []byte) ([]byte, error) {
	nonce := make([]byte, cn.aead.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return nil, err
	}
	// combined = nonce || ciphertext || tag，与 Mac 端 AES.GCM.SealedBox(combined:) 一致
	return cn.aead.Seal(nonce, nonce, plain, nil), nil
}

func (cn *Conn) decrypt(ct []byte) ([]byte, error) {
	ns := cn.aead.NonceSize()
	if len(ct) < ns+cn.aead.Overhead() {
		return nil, ErrCrypto
	}
	plain, err := cn.aead.Open(nil, ct[:ns], ct[ns:], nil)
	if err != nil {
		return nil, ErrCrypto
	}
	return plain, nil
}

// ---------------------------------------------------------------- 明文帧（握手）

// SendPlain 发送明文帧，仅用于握手阶段。
func (cn *Conn) SendPlain(t MsgType, body []byte) error {
	if len(body) > math.MaxUint16 {
		return fmt.Errorf("帧体过大: %d", len(body))
	}
	frame := make([]byte, 3+len(body))
	frame[0] = byte(t)
	binary.LittleEndian.PutUint16(frame[1:], uint16(len(body)))
	copy(frame[3:], body)
	return cn.writeAll(frame)
}

// RecvPlain 读取明文帧。
func (cn *Conn) RecvPlain() (MsgType, []byte, error) {
	head, err := cn.readN(3)
	if err != nil {
		return 0, nil, err
	}
	t := MsgType(head[0])
	n := int(binary.LittleEndian.Uint16(head[1:]))
	body, err := cn.readN(n)
	if err != nil {
		return 0, nil, err
	}
	return t, body, nil
}

// ---------------------------------------------------------------- 加密帧

// Send 发送加密的普通帧（uint16 长度）。
func (cn *Conn) Send(t MsgType, body []byte) error {
	ct, err := cn.encrypt(body)
	if err != nil {
		return err
	}
	if len(ct) > math.MaxUint16 {
		return fmt.Errorf("帧体过大: %d", len(ct))
	}
	frame := make([]byte, 3+len(ct))
	frame[0] = byte(t)
	binary.LittleEndian.PutUint16(frame[1:], uint16(len(ct)))
	copy(frame[3:], ct)
	return cn.writeAll(frame)
}

// Recv 读取并解密一个普通帧（uint16 长度）。
func (cn *Conn) Recv() (MsgType, []byte, error) {
	head, err := cn.readN(3)
	if err != nil {
		return 0, nil, err
	}
	t := MsgType(head[0])
	n := int(binary.LittleEndian.Uint16(head[1:]))
	ct, err := cn.readN(n)
	if err != nil {
		return 0, nil, err
	}
	plain, err := cn.decrypt(ct)
	if err != nil {
		return 0, nil, err
	}
	if t == MsgChunk {
		// 数据块正常不走这里，但为兼容性保留解析结果
		return MsgChunk, plain, nil
	}
	return t, plain, nil
}

// SendChunk 发送数据块（uint32 长度，与 Mac 端大块帧一致）。
func (cn *Conn) SendChunk(plain []byte) error {
	ct, err := cn.encrypt(plain)
	if err != nil {
		return err
	}
	frame := make([]byte, 5+len(ct))
	frame[0] = byte(MsgChunk)
	binary.LittleEndian.PutUint32(frame[1:], uint32(len(ct)))
	copy(frame[5:], ct)
	return cn.writeAll(frame)
}

// RecvAny 读取任意帧：数据块用 uint32 长度，其余用 uint16。
func (cn *Conn) RecvAny() (MsgType, []byte, error) {
	head, err := cn.readN(1)
	if err != nil {
		return 0, nil, err
	}
	t := MsgType(head[0])

	if t == MsgChunk {
		lb, err := cn.readN(4)
		if err != nil {
			return 0, nil, err
		}
		n := int(binary.LittleEndian.Uint32(lb))
		if n < 28 || n > MaxFrameLen+64 {
			return 0, nil, fmt.Errorf("%w: 块长度 %d 异常", ErrProtocol, n)
		}
		ct, err := cn.readN(n)
		if err != nil {
			return 0, nil, err
		}
		plain, err := cn.decrypt(ct)
		if err != nil {
			return 0, nil, err
		}
		return MsgChunk, plain, nil
	}

	lb, err := cn.readN(2)
	if err != nil {
		return 0, nil, err
	}
	n := int(binary.LittleEndian.Uint16(lb))
	ct, err := cn.readN(n)
	if err != nil {
		return 0, nil, err
	}
	plain, err := cn.decrypt(ct)
	if err != nil {
		return 0, nil, err
	}
	if t == MsgError {
		r := NewReader(plain)
		if reason, e := r.String(); e == nil {
			return 0, nil, &Rejected{Reason: reason}
		}
		return 0, nil, &Rejected{Reason: "未知原因"}
	}
	return t, plain, nil
}

// Dial 连接对端。
func Dial(host string, port uint16, timeout time.Duration) (*Conn, error) {
	addr := net.JoinHostPort(host, fmt.Sprint(port))
	d := net.Dialer{Timeout: timeout}
	c, err := d.Dial("tcp", addr)
	if err != nil {
		return nil, fmt.Errorf("连接 %s 失败: %w", addr, err)
	}
	return NewConn(c)
}
