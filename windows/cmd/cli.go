//go:build ignore

// 命令行模式，用于与 macOS 版互通测试。
//
//	go run cmd/cli.go --receive --dir 保存目录 [--port 7777]
//	go run cmd/cli.go --send 1.2.3.4 [--port 7777] 文件或目录...
package main

import (
	"flag"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"time"

	"lantransfer/internal/proto"
)

func main() {
	recv := flag.Bool("receive", false, "接收模式")
	sendTo := flag.String("send", "", "发送到指定 IP")
	dir := flag.String("dir", "", "接收保存目录")
	port := flag.Int("port", int(proto.Port), "端口")
	yes := flag.Bool("yes", false, "接收时不询问，全部接受")
	flag.Parse()

	log := proto.NewLogger(func(s string) { fmt.Println(s) })
	progress := func(st proto.Stats) {
		pct := 0.0
		if st.Total > 0 {
			pct = float64(st.Bytes) / float64(st.Total) * 100
		}
		fmt.Printf("\r  %.1f%% %s / %s %s   ",
			pct, proto.HumanSize(st.Bytes), proto.HumanSize(st.Total), proto.HumanSpeed(st.Speed))
	}

	switch {
	case *recv:
		saveDir := *dir
		if saveDir == "" {
			home, _ := os.UserHomeDir()
			saveDir = filepath.Join(home, "Downloads")
		}
		ln, err := net.Listen("tcp", fmt.Sprintf(":%d", *port))
		if err != nil {
			fmt.Printf("❌ 监听失败: %v\n", err)
			os.Exit(1)
		}
		fmt.Printf("接收模式，端口 %d，保存到 %s\n等待连接…\n", *port, saveDir)
		c, err := ln.Accept()
		if err != nil {
			fmt.Printf("❌ %v\n", err)
			os.Exit(1)
		}
		conn, err := proto.NewConn(c)
		if err != nil {
			fmt.Printf("❌ %v\n", err)
			os.Exit(1)
		}
		defer conn.Close()
		var onOffer func([]proto.RemoteFile) []int
		if !*yes {
			onOffer = func(rs []proto.RemoteFile) []int {
				fmt.Println("收到清单：")
				for i, r := range rs {
					fmt.Printf("  %d. %s  %s\n", i, r.RelPath, proto.HumanSize(r.Size))
				}
				fmt.Print("回车=全部接收：")
				var line string
				fmt.Scanln(&line)
				return nil
			}
		}
		rv := proto.NewReceiver(conn, saveDir, log, progress, onOffer)
		if err := rv.Run(nil); err != nil {
			fmt.Printf("\n❌ 接收失败: %v\n", err)
			os.Exit(1)
		}
		fmt.Println("\n✅ 接收完成")
		fmt.Println("DONE_MARK")

	case *sendTo != "":
		paths := flag.Args()
		if len(paths) == 0 {
			fmt.Println("用法: --send IP 文件...")
			os.Exit(1)
		}
		items, err := proto.Expand(paths)
		if err != nil {
			fmt.Printf("❌ 展开文件失败: %v\n", err)
			os.Exit(1)
		}
		var total int64
		for _, it := range items {
			total += it.Size
		}
		fmt.Printf("发送 %d 项，共 %s，到 %s:%d\n", len(items), proto.HumanSize(total), *sendTo, *port)
		conn, err := proto.Dial(*sendTo, uint16(*port), 10*time.Second)
		if err != nil {
			fmt.Printf("❌ %v\n", err)
			os.Exit(1)
		}
		defer conn.Close()
		s := proto.NewSender(conn, items, log, progress)
		if err := s.Run(nil); err != nil {
			fmt.Printf("\n❌ 发送失败: %v\n", err)
			os.Exit(1)
		}
		fmt.Println("\n✅ 发送完成")
		fmt.Println("DONE_MARK")

	default:
		fmt.Println("用法:")
		fmt.Println("  go run cmd/cli.go --receive [--dir 目录] [--port 7777] [--yes]")
		fmt.Println("  go run cmd/cli.go --send IP [--port 7777] 文件...")
		os.Exit(1)
	}
}
