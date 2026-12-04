import Foundation
import CryptoKit

// MARK: - 命令行模式
//
// 用法：
//   LANTransfer --receive  [--dir 保存目录] [--port 7777] [--yes]    （接收，--yes 表示不问直接全收）
//   LANTransfer --send 1.2.3.4 [--port 7777] 文件或文件夹...
//   LANTransfer --selftest                                          （本机回环自测）
//
// 图形界面版不带任何参数启动。

enum CLI {
    // MARK: 接收

    static func run(_ args: [String]) {
        if args.contains("--send") {
            runSend(args)
        } else {
            runReceive(args)
        }
    }

    private static func value(_ args: [String], _ flag: String) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    private static func runReceive(_ args: [String]) {
        let port = UInt16(value(args, "--port") ?? "") ?? Protocol_.port
        let dir = URL(fileURLWithPath: value(args, "--dir")
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").path)
        let autoAccept = args.contains("--yes")

        print("接收模式：监听 \(port)，保存到 \(dir.path)")
        for ip in HostInfo.plainIPs() { print("  本机 IP：\(ip)") }
        print("等待连接…（Ctrl-C 退出）")

        let sem = DispatchSemaphore(value: 0)
        let srv = TCPServer()
        do {
            try srv.start(port: port) { fd in
                DispatchQueue.global().async {
                    let ok = handleOne(fd: fd, dir: dir, autoAccept: autoAccept)
                    if ok { sem.signal() } else { sem.signal() }
                }
            }
        } catch {
            print("❌ \(error.localizedDescription)")
            exit(1)
        }
        sem.wait()
        Thread.sleep(forTimeInterval: 0.2)
        print("连接处理结束")
        exit(0)
    }

    private static func handleOne(fd: Int32, dir: URL, autoAccept: Bool) -> Bool {
        let conn = Conn(fd: fd, key: SymmetricKey(size: .bits128))
        let sem = DispatchSemaphore(value: 0)
        let receiver = Receiver(
            conn: conn,
            saveDir: dir,
            onOffer: { remote in
                if autoAccept {
                    print("收到清单 \(remote.count) 项：")
                    for f in remote.prefix(20) {
                        print("   \(f.isDirectory ? "[目录]" : "")\(f.name)  \(humanSize(f.size))")
                    }
                    return Set(0..<remote.count)
                }
                print("收到清单 \(remote.count) 项：")
                for (i, f) in remote.enumerated() {
                    print("  \(i). \(f.isDirectory ? "[目录]" : "")\(f.name)  \(humanSize(f.size))")
                }
                print("输入要接收的序号（空格分隔，直接回车=全部）：", terminator: "")
                let line = readLine() ?? ""
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.isEmpty { return Set(0..<remote.count) }
                return Set(t.split(separator: " ").compactMap { Int($0) })
            },
            onProgress: { stats in
                printProgress(stats, prefix: "接收")
            }
        )
        Task {
            do {
                try await receiver.run()
                print("\n✅ 接收完成")
            } catch {
                print("\n❌ \(error.localizedDescription)")
            }
            conn.close()
            sem.signal()
        }
        sem.wait()
        return true
    }

    // MARK: 发送

    private static func runSend(_ args: [String]) {
        guard let host = value(args, "--send") else {
            print("用法：LANTransfer --send <IP> [--port 7777] <文件...>")
            exit(1)
        }
        let port = UInt16(value(args, "--port") ?? "") ?? Protocol_.port
        // 收集文件：跳过 --send/--port 及其值
        var paths: [String] = []
        var skip = false
        for (i, a) in args.enumerated() {
            if skip { skip = false; continue }
            if a == "--send" || a == "--port" { skip = true; continue }
            if a.hasPrefix("--") { continue }
            _ = i
            paths.append(a)
        }
        let urls = paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        // 目录需要递归展开，否则里面的文件会丢
        let items = FileItem.expand(urls)
        guard !items.isEmpty else {
            print("❌ 没有可发送的文件")
            exit(1)
        }
        print("发送到 \(host):\(port)，共 \(items.count) 项，\(humanSize(items.reduce(0) { $0 + $1.size }))")

        do {
            let fd = try tcpConnect(host: host, port: port)
            let conn = Conn(fd: fd, key: SymmetricKey(size: .bits128))
            let sender = Sender(conn: conn, files: items) { stats in
                printProgress(stats, prefix: "发送")
            }
            try sender.run()
            print("\n✅ 发送完成")
            conn.close()
        } catch {
            print("\n❌ \(error.localizedDescription)")
            exit(1)
        }
    }

    // MARK: 进度

    private static var lastPrint = Date.distantPast
    private static func printProgress(_ s: TransferStats, prefix: String) {
        let now = Date()
        let isLast = s.done || s.sentBytes >= s.totalBytes
        guard now.timeIntervalSince(lastPrint) > 0.25 || isLast else { return }
        lastPrint = now
        let pct = s.totalBytes > 0 ? Double(s.sentBytes) / Double(s.totalBytes) * 100 : 0
        let bar = String(repeating: "█", count: Int(pct / 4)) + String(repeating: "░", count: 25 - Int(pct / 4))
        let name = s.currentFile.count > 28 ? String(s.currentFile.prefix(25)) + "…" : s.currentFile
        print(String(format: "\r%@ %@ %5.1f%% %@ %@ → %@    ",
                     prefix, bar, pct,
                     humanSize(s.sentBytes),
                     humanSpeed(s.speed),
                     name), terminator: "")
        fflush(stdout)
    }

    // MARK: 自测

    /// 在本机回环上跑完整流程：建临时目录 → 生成大文件 → 本地监听 → 发送 → 校验字节一致。
    static func runSelfTest(_ args: [String]) {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lanselftest-\(UUID().uuidString)")
        let srcDir = base.appendingPathComponent("src")
        let dstDir = base.appendingPathComponent("dst")
        try? fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let sizeMB = Int(value(args, "--size") ?? "") ?? 64
        let size = sizeMB * 1024 * 1024
        let testFile = srcDir.appendingPathComponent("测试大文件.bin")

        var seed: UInt64 = 0x1234_5678_9abc_def0
        var blob = Data(capacity: size)
        var chunk = Data(capacity: 1 << 16)
        while blob.count < size {
            chunk.removeAll(keepingCapacity: true)
            for _ in 0..<(1 << 16) {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                chunk.append(UInt8(truncatingIfNeeded: seed >> 33))
            }
            blob.append(chunk)
        }
        try! blob.prefix(size).write(to: testFile)
        // 目录 + 小文件
        let subDir = srcDir.appendingPathComponent("子目录")
        try? fm.createDirectory(at: subDir, withIntermediateDirectories: true)
        try? "hello 局域网\n".write(to: subDir.appendingPathComponent("说明.txt"), atomically: true, encoding: .utf8)
        try? Data().write(to: srcDir.appendingPathComponent("空文件.dat"))

        print("自测：生成 \(sizeMB) MB 测试文件于 \(srcDir.path)")

        let port = UInt16.random(in: 20000...40000)
        let srv = TCPServer()
        let recvDone = DispatchSemaphore(value: 0)

        do {
            try srv.start(port: port) { fd in
                DispatchQueue.global().async {
                    let conn = Conn(fd: fd, key: SymmetricKey(size: .bits128))
                    let receiver = Receiver(conn: conn, saveDir: dstDir,
                                            onOffer: { remote in Set(0..<remote.count) },
                                            onProgress: { _ in })
                    Task {
                        do {
                            try await receiver.run()
                        } catch {
                            print("\n接收侧错误：\(error.localizedDescription)")
                        }
                        conn.close()
                        recvDone.signal()
                    }
                }
            }
        } catch {
            print("❌ 监听失败：\(error.localizedDescription)")
            exit(1)
        }

        let start = Date()
        do {
            let fd = try tcpConnect(host: "127.0.0.1", port: port)
            let conn = Conn(fd: fd, key: SymmetricKey(size: .bits128))
            // 展开 src 目录里的内容（不含 src 本身）
            let children = (try? fm.contentsOfDirectory(at: srcDir, includingPropertiesForKeys: nil)) ?? []
            let items = FileItem.expand(children)
            print("发送 \(items.count) 项：\(items.map(\.name).joined(separator: ", "))")
            let sender = Sender(conn: conn, files: items) { stats in
                printProgress(stats, prefix: "自测")
            }
            try sender.run()
            conn.close()
        } catch {
            print("\n❌ 发送失败：\(error.localizedDescription)")
            srv.stop()
            exit(1)
        }
        _ = recvDone.wait(timeout: .now() + 30)
        srv.stop()
        let elapsed = Date().timeIntervalSince(start)
        print("\n传输用时 \(String(format: "%.2f", elapsed)) 秒，约 \(humanSpeed(Double(size) / elapsed))")

        // 校验
        var failures: [String] = []
        func compare(_ rel: String) {
            let a = srcDir.appendingPathComponent(rel)
            let b = dstDir.appendingPathComponent(rel)
            guard let da = try? Data(contentsOf: a), let db = try? Data(contentsOf: b) else {
                failures.append("缺失：\(rel)")
                return
            }
            if da != db { failures.append("内容不一致：\(rel)") }
        }
        compare("测试大文件.bin")
        compare("子目录/说明.txt")
        compare("空文件.dat")

        if failures.isEmpty {
            print("✅ 自测通过：文件完全一致")
            exit(0)
        } else {
            print("❌ 自测失败：")
            for f in failures { print("   - \(f)") }
            exit(1)
        }
    }
}

// MARK: - 断点续传自测

extension CLI {
    /// 手工构造“接收方已有部分 .part”的场景，验证 resume 分支。
    static func runResumeTest() {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lanresume-\(UUID().uuidString)")
        let srcDir = base.appendingPathComponent("src")
        let dstDir = base.appendingPathComponent("dst")
        try? fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let size = 8 * 1024 * 1024
        var blob = Data(count: size)
        for i in 0..<size { blob[i] = UInt8(truncatingIfNeeded: i &* 31 &+ 7) }
        let src = srcDir.appendingPathComponent("resume.bin")
        try! blob.write(to: src)
        // 预置 3MB 的 .part（与源文件前 3MB 相同）
        let part = dstDir.appendingPathComponent(".resume.bin.part")
        try! blob.prefix(3 * 1024 * 1024).write(to: part)

        let port = UInt16.random(in: 20000...40000)
        let srv = TCPServer()
        let done = DispatchSemaphore(value: 0)
        do {
            try srv.start(port: port) { fd in
                DispatchQueue.global().async {
                    let conn = Conn(fd: fd, key: SymmetricKey(size: .bits128))
                    let r = Receiver(conn: conn, saveDir: dstDir,
                                     onOffer: { _ in Set([0]) },
                                     onProgress: { _ in })
                    Task {
                        try? await r.run()
                        conn.close()
                        done.signal()
                    }
                }
            }
        } catch { print("监听失败"); exit(1) }

        do {
            let fd = try tcpConnect(host: "127.0.0.1", port: port)
            let conn = Conn(fd: fd, key: SymmetricKey(size: .bits128))
            let item = FileItem.make(from: src)!
            let sender = Sender(conn: conn, files: [item]) { _ in }
            try sender.run()
            conn.close()
        } catch { print("发送失败：\(error.localizedDescription)"); exit(1) }
        _ = done.wait(timeout: .now() + 20)
        srv.stop()

        let out = dstDir.appendingPathComponent("resume.bin")
        if let d = try? Data(contentsOf: out), d == blob {
            print("✅ 断点续传自测通过（源 \(size) 字节，已存在 3 MB 的部分文件，最终一致）")
            exit(0)
        } else {
            print("❌ 断点续传自测失败")
            exit(1)
        }
    }
}
