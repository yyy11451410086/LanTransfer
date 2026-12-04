//go:build ignore

// 协议层自测：在本机回环上跑完整收发流程并校验字节一致。
// 运行：go run cmd/selftest.go [大小MB]
package main

import (
	"bytes"
	"crypto/rand"
	"fmt"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"time"

	"lantransfer/internal/proto"
)

func main() {
	sizeMB := 64
	if len(os.Args) > 1 {
		if v, err := strconv.Atoi(os.Args[1]); err == nil {
			sizeMB = v
		}
	}

	base, err := os.MkdirTemp("", "golanselftest-")
	if err != nil {
		panic(err)
	}
	defer os.RemoveAll(base)
	srcDir := filepath.Join(base, "src")
	dstDir := filepath.Join(base, "dst")
	_ = os.MkdirAll(filepath.Join(srcDir, "子目录"), 0o755)
	_ = os.MkdirAll(dstDir, 0o755)

	// 造数据
	bigPath := filepath.Join(srcDir, "测试大文件.bin")
	size := sizeMB * 1024 * 1024
	buf := make([]byte, size)
	if _, err := rand.Read(buf); err != nil {
		panic(err)
	}
	if err := os.WriteFile(bigPath, buf, 0o644); err != nil {
		panic(err)
	}
	_ = os.WriteFile(filepath.Join(srcDir, "子目录", "说明.txt"), []byte("hello 局域网\n"), 0o644)
	_ = os.WriteFile(filepath.Join(srcDir, "空文件.dat"), nil, 0o644)

	fmt.Printf("自测：%d MB 测试文件于 %s\n", sizeMB, srcDir)

	log := proto.NewLogger(nil)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		panic(err)
	}
	port := ln.Addr().(*net.TCPAddr).Port
	defer ln.Close()

	recvErr := make(chan error, 1)
	go func() {
		c, err := ln.Accept()
		if err != nil {
			recvErr <- err
			return
		}
		conn, err := proto.NewConn(c)
		if err != nil {
			recvErr <- err
			return
		}
		defer conn.Close()
		rv := proto.NewReceiver(conn, dstDir, log, nil, nil)
		recvErr <- rv.Run(nil)
	}()

	entries, _ := os.ReadDir(srcDir)
	var paths []string
	for _, e := range entries {
		paths = append(paths, filepath.Join(srcDir, e.Name()))
	}
	items, err := proto.Expand(paths)
	if err != nil {
		panic(err)
	}
	fmt.Printf("发送 %d 项\n", len(items))

	start := time.Now()
	conn, err := proto.Dial("127.0.0.1", uint16(port), 10*time.Second)
	if err != nil {
		panic(err)
	}
	defer conn.Close()
	sender := proto.NewSender(conn, items, log, func(s proto.Stats) {
		if s.Bytes == s.Total || s.Bytes%(64*1024*1024) == 0 {
			pct := 0.0
			if s.Total > 0 {
				pct = float64(s.Bytes) / float64(s.Total) * 100
			}
			fmt.Printf("\r  %.1f%% %s %s", pct, proto.HumanSize(s.Bytes), proto.HumanSpeed(s.Speed))
		}
	})
	if err := sender.Run(nil); err != nil {
		fmt.Printf("\n❌ 发送失败：%v\n", err)
		os.Exit(1)
	}
	if err := <-recvErr; err != nil {
		fmt.Printf("\n❌ 接收失败：%v\n", err)
		os.Exit(1)
	}
	elapsed := time.Since(start)
	fmt.Printf("\n传输用时 %.2fs，约 %s\n", elapsed.Seconds(),
		proto.HumanSpeed(float64(size)/elapsed.Seconds()))

	// 校验
	fails := 0
	check := func(rel string) {
		a, err1 := os.ReadFile(filepath.Join(srcDir, rel))
		b, err2 := os.ReadFile(filepath.Join(dstDir, rel))
		if err1 != nil || err2 != nil {
			fmt.Printf("❌ 缺失：%s\n", rel)
			fails++
			return
		}
		if !bytes.Equal(a, b) {
			fmt.Printf("❌ 内容不一致：%s\n", rel)
			fails++
		}
	}
	check("测试大文件.bin")
	check("子目录/说明.txt")
	check("空文件.dat")

	if fails == 0 {
		fmt.Println("✅ 自测通过：文件完全一致")
		return
	}
	fmt.Printf("❌ 自测失败，%d 处问题\n", fails)
	os.Exit(1)
}

var _ = big.NewInt
