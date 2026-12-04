import Foundation
import CryptoKit

// MARK: - 接收端

final class Receiver {
    let session: Session
    private let conn: Conn
    private let saveDir: URL
    private let onProgress: ProgressHandler
    /// 收到清单后调用，异步等待用户勾选。由 UI 层负责挂起与恢复。
    private let onOffer: ([RemoteFile]) async -> Set<Int>
    private var stats = TransferStats()
    private let meter = SpeedMeter()
    private var finishedBytes: Int64 = 0

    /// 接收方拿到的文件元数据。
    struct RemoteFile {
        let name: String
        let isDirectory: Bool
        let size: Int64
        let modified: Date?
    }

    init(conn: Conn,
         saveDir: URL,
         onOffer: @escaping ([RemoteFile]) async -> Set<Int>,
         onProgress: @escaping ProgressHandler) {
        self.conn = conn
        self.saveDir = saveDir
        self.onOffer = onOffer
        self.onProgress = onProgress
        self.session = Session(key: SymmetricKey(size: .bits256))
    }

    func run() async throws {
        // 1) 等握手
        let (t, body) = try conn.recvPlain()
        guard t == .hello else { throw TransferError.protocolViolation("对方未按协议握手") }
        var hr = FrameReader(body)
        let ver = try hr.u32()
        let remoteName = try hr.string()
        guard ver == UInt32(Protocol_.version) else {
            try? conn.sendPlain(.error) { $0.string("版本不一致：对方 v\(ver)，本机 v\(Protocol_.version)") }
            throw TransferError.rejected("对方版本 v\(ver) 与本机 v\(Protocol_.version) 不一致，请两边用同一个程序")
        }
        // 生成会话密钥并回传给对方
        let rawKey = session.key.withUnsafeBytes { Data($0) }
        try conn.sendPlain(.helloAck) { b in
            b.u32(UInt32(Protocol_.version))
            b.string(HostInfo.name)
            b.bytes(rawKey)
        }
        // 发送方的连接也切到该密钥；之后所有帧都是加密的
        conn.rekey(session.key)
        log("\(remoteName) 已连接")

        // 2) 收清单，交给 UI 让用户挑
        let (ot, ob) = try conn.recv()
        guard ot == .offer else { throw TransferError.protocolViolation("期望文件清单") }
        var orr = FrameReader(ob)
        let count = Int(try orr.u32())
        guard count >= 0, count <= 200_000 else {
            throw TransferError.protocolViolation("清单条数异常")
        }
        var remote: [RemoteFile] = []
        remote.reserveCapacity(count)
        for _ in 0..<count {
            let name = try orr.string()
            let isDir = try orr.bool()
            let size = Int64(bitPattern: try orr.u64())
            let ts = Int64(bitPattern: try orr.u64())
            let mod = ts > 0 ? Date(timeIntervalSince1970: TimeInterval(ts)) : nil
            remote.append(RemoteFile(name: name, isDirectory: isDir, size: max(0, size), modified: mod))
        }
        let chosen = await onOffer(remote)
        try conn.send(.accept) { b in
            b.u32(UInt32(chosen.count))
            for i in chosen.sorted() {
                b.u32(UInt32(i))
            }
        }
        guard !chosen.isEmpty else {
            log("未选择任何文件，结束")
            // 等对方 end
            _ = try? conn.recv()
            return
        }
        stats.totalBytes = chosen.reduce(0) { sum, i in
            sum + (i < remote.count && !remote[i].isDirectory ? remote[i].size : 0)
        }
        try FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
        log("开始接收 \(chosen.count) 项，保存到 \(saveDir.path)")

        // 3) 逐个文件收
        var recvCount = 0
        while true {
            if session.isCancelled { throw TransferError.cancelled }
            let (ft, fb) = try conn.recv()
            if ft == .end { break }
            guard ft == .fileStart else {
                throw TransferError.protocolViolation("期望文件开始标记")
            }
            var fr = FrameReader(fb)
            let name = try fr.string()
            let isDir = try fr.bool()
            let size = Int64(bitPattern: try fr.u64())
            try receiveOne(name: name, isDirectory: isDir, size: max(0, size))
            recvCount += 1
        }

        try conn.send(.done)
        stats.done = true
        stats.speed = 0
        stats.eta = 0
        onProgress(stats)
        log("接收完成，共 \(recvCount) 项")
    }

    private func receiveOne(name: String, isDirectory: Bool, size: Int64) throws {
        // 相对路径逐段清洗，防止 ../ 越界
        let parts = name.split(separator: "/").map { sandboxSafeName(String($0)) }.filter { !$0.isEmpty }
        guard !parts.isEmpty else {
            throw TransferError.protocolViolation("文件名无效")
        }
        let safe = parts.joined(separator: "/")
        let dest = parts.reduce(saveDir) { $0.appendingPathComponent($1) }
        let parent = dest.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        let part = parent.appendingPathComponent("." + (parts.last ?? "x") + ".part")

        if isDirectory {
            try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            try conn.send(.resume) { $0.u64(0) }
            let (t, _) = try conn.recv()
            guard t == .fileEnd else { throw TransferError.protocolViolation("期望目录结束") }
            log("📁 \(safe)")
            return
        }

        // 断点续传：若已有 .part 文件，从它的长度继续
        var offset: UInt64 = 0
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: part.path),
           let n = (attrs[.size] as? NSNumber)?.uint64Value {
            offset = n
        }
        // 已经完整下载过的文件直接跳过
        if let attrs = try? fm.attributesOfItem(atPath: dest.path),
           let n = (attrs[.size] as? NSNumber)?.uint64Value,
           Int64(n) == size, size > 0 {
            log("⏭ \(safe) 已存在且大小一致，跳过")
            // 告诉对方“从末尾开始”，它会立即发 fileEnd
            try conn.send(.resume) { $0.u64(UInt64(size)) }
            let (t, _) = try conn.recv()
            guard t == .fileEnd else { throw TransferError.protocolViolation("期望文件结束") }
            finishedBytes += size
            stats.sentBytes = finishedBytes
            publish()
            return
        }
        if offset > UInt64(size) || (offset == UInt64(size) && size == 0) {
            offset = 0
        }
        // 若 .part 恰好等于完整大小，删掉重来
        if offset == UInt64(size), size > 0 {
            try? fm.removeItem(at: part)
            offset = 0
        }

        try conn.send(.resume) { $0.u64(offset) }
        stats.currentFile = safe
        stats.sentBytes = finishedBytes + Int64(offset)
        meter.reset()
        meter.record(stats.sentBytes)
        publish()
        log(offset > 0 ? "↓ \(safe) 从 \(humanSize(Int64(offset))) 续传（共 \(humanSize(size))）"
                       : "↓ \(safe)（\(humanSize(size))）")

        if !fm.fileExists(atPath: part.path) {
            fm.createFile(atPath: part.path, contents: nil)
        }
        let fh: FileHandle
        do {
            fh = try FileHandle(forWritingTo: part)
        } catch {
            throw TransferError.disk("无法写入 \(part.path)：\(error.localizedDescription)")
        }
        defer { try? fh.close() }
        do {
            try fh.seek(toOffset: offset)
        } catch {
            throw TransferError.disk("定位失败：\(error.localizedDescription)")
        }

        var written = offset
        while true {
            if session.isCancelled { throw TransferError.cancelled }
            let (t, payload) = try conn.recvAny()
            if t == .fileEnd { break }
            guard t == .chunk else {
                throw TransferError.protocolViolation("期望数据块，收到 \(t)")
            }
            let chunk = payload
            do {
                try fh.write(contentsOf: chunk)
            } catch {
                throw TransferError.disk("写入失败：\(error.localizedDescription)")
            }
            written += UInt64(chunk.count)
            stats.sentBytes = finishedBytes + Int64(written)
            publish()
        }
        try? fh.close()

        if Int64(written) != size {
            // 大小不一致：保留 .part 以便下次续传
            throw TransferError.protocolViolation("\(safe) 接收 \(written) 字节，与声明 \(size) 不符")
        }
        // 落盘后再改名，保证“完成”标记可靠
        do {
            try syncToDisk(part)
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.moveItem(at: part, to: dest)
        } catch {
            throw TransferError.disk("完成改名失败：\(error.localizedDescription)")
        }
        finishedBytes += size
        stats.sentBytes = finishedBytes
        publish()
    }

    private func syncToDisk(_ url: URL) throws {
        let fd = open(url.path, O_WRONLY)
        guard fd >= 0 else { return }
        fsync(fd)
        close(fd)
    }

    private func publish() {
        if session.isCancelled { return }
        meter.record(stats.sentBytes)
        let sp = meter.speed()
        stats.speed = sp
        if sp > 0, stats.totalBytes > stats.sentBytes {
            stats.eta = Double(stats.totalBytes - stats.sentBytes) / sp
        } else {
            stats.eta = 0
        }
        onProgress(stats)
    }

    private func log(_ s: String) {
        LogCenter.shared.log(s)
    }
}
