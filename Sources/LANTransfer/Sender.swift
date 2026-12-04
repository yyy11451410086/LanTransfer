import Foundation
import CryptoKit

// MARK: - 进度

struct TransferStats {
    var sentBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var currentFile: String = ""
    var speed: Double = 0
    var eta: Double = .infinity
    var done: Bool = false
}

typealias ProgressHandler = (TransferStats) -> Void

/// 滑动窗口测速。
final class SpeedMeter {
    private var samples: [(Date, Int64)] = []
    private let lock = NSLock()

    func record(_ total: Int64) {
        lock.lock()
        let now = Date()
        samples.append((now, total))
        let cutoff = now.addingTimeInterval(-3)
        samples.removeAll { $0.0 < cutoff }
        lock.unlock()
    }

    func speed() -> Double {
        lock.lock(); defer { lock.unlock() }
        guard let first = samples.first, let last = samples.last else { return 0 }
        let dt = last.0.timeIntervalSince(first.0)
        guard dt > 0.3 else { return 0 }
        return Double(last.1 - first.1) / dt
    }

    func reset() {
        lock.lock(); samples.removeAll(); lock.unlock()
    }
}

/// 传输会话：取消标志 + 本次连接的加密密钥。
final class Session {
    let key: SymmetricKey
    private var cancelled = false
    private let lock = NSLock()

    init(key: SymmetricKey) { self.key = key }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }
}

// MARK: - 发送端

final class Sender {
    let session = Session(key: SymmetricKey(size: .bits256))
    private let conn: Conn
    private let files: [FileItem]
    private let onProgress: ProgressHandler
    private var stats = TransferStats()
    private let meter = SpeedMeter()
    /// 已完成文件的字节数，用于计算整体进度。
    private var finishedBytes: Int64 = 0

    init(conn: Conn, files: [FileItem], onProgress: @escaping ProgressHandler) {
        self.conn = conn
        self.files = files
        self.onProgress = onProgress
        stats.totalBytes = files.reduce(0) { $0 + $1.size }
    }

    func run() throws {
        // 1) 握手：发送版本和本机名，接收方回版本、本机名、以及本次会话密钥
        try conn.sendPlain(.hello) { b in
            b.u32(UInt32(Protocol_.version))
            b.string(HostInfo.name)
        }
        let (t, body) = try conn.recvPlain()
        guard t == .helloAck else { throw TransferError.protocolViolation("握手应答不正确") }
        var hr = FrameReader(body)
        let ver = try hr.u32()
        let remoteName = try hr.string()
        guard ver == UInt32(Protocol_.version) else {
            throw TransferError.rejected("对方版本 v\(ver) 与本机 v\(Protocol_.version) 不一致，请两边用同一个程序")
        }
        let rawKey = try hr.bytes(32)
        // 由接收方生成的会话密钥，之后所有帧都用它做 AES-GCM
        conn.rekey(SymmetricKey(data: rawKey))
        log("已连接：\(remoteName)")

        // 2) 发送清单，等待对方挑选
        try conn.send(.offer) { b in
            b.u32(UInt32(files.count))
            for f in files {
                b.string(f.relativePath)
                b.bool(f.isDirectory)
                b.u64(UInt64(max(0, f.size)))
                b.u64(UInt64((f.modified?.timeIntervalSince1970 ?? 0).rounded()))
            }
        }
        let (at, ab) = try conn.recv()
        guard at == .accept else { throw TransferError.protocolViolation("期望接受清单") }
        var ar = FrameReader(ab)
        let n = Int(try ar.u32())
        var chosen = Set<Int>()
        for _ in 0..<n {
            chosen.insert(Int(try ar.u32()))
        }
        let selected = chosen.sorted().compactMap { idx -> FileItem? in
            (idx >= 0 && idx < files.count) ? files[idx] : nil
        }
        guard !selected.isEmpty else {
            log("对方没有选择任何文件，结束")
            try conn.send(.end)
            return
        }
        log("对方选择接收 \(selected.count) 项")

        // 3) 逐个文件发送
        for (i, file) in selected.enumerated() {
            if session.isCancelled { throw TransferError.cancelled }
            stats.currentFile = file.name
            try sendOne(file, displayIndex: i + 1, totalCount: selected.count)
            finishedBytes += file.size
        }

        try conn.send(.end)
        let (dt, _) = try conn.recv()
        guard dt == .done else { throw TransferError.protocolViolation("期望完成确认") }
        stats.sentBytes = stats.totalBytes
        stats.done = true
        stats.speed = 0
        stats.eta = 0
        onProgress(stats)
        log("全部发送完成")
    }

    private func sendOne(_ file: FileItem, displayIndex: Int, totalCount: Int) throws {
        try conn.send(.fileStart) { b in
            b.string(file.relativePath)
            b.bool(file.isDirectory)
            b.u64(UInt64(max(0, file.size)))
        }
        let (t, body) = try conn.recv()
        guard t == .resume else { throw TransferError.protocolViolation("期望续传位置") }
        var rr = FrameReader(body)
        var offset = try rr.u64()
        if offset > UInt64(max(0, file.size)) { offset = 0 }

        stats.currentFile = "\(displayIndex)/\(totalCount) \(file.relativePath)"
        stats.sentBytes = finishedBytes + Int64(offset)
        meter.reset()
        meter.record(stats.sentBytes)
        publish()

        if file.isDirectory {
            try conn.send(.fileEnd)
            return
        }
        if offset > 0 {
            log("→ \(file.relativePath)：从 \(humanSize(Int64(offset))) 处续传")
        } else {
            log("→ \(file.relativePath)（\(humanSize(file.size))）")
        }

        let fh: FileHandle
        do {
            fh = try FileHandle(forReadingFrom: file.url)
        } catch {
            throw TransferError.disk("打不开 \(file.relativePath)：\(error.localizedDescription)")
        }
        defer { try? fh.close() }
        do {
            try fh.seek(toOffset: offset)
        } catch {
            throw TransferError.disk("定位失败：\(error.localizedDescription)")
        }

        var sent = offset
        let total = UInt64(max(0, file.size))
        while sent < total {
            if session.isCancelled { throw TransferError.cancelled }
            let want = Int(min(UInt64(Protocol_.chunkSize), total - sent))
            let chunk: Data
            do {
                chunk = try fh.read(upToCount: want) ?? Data()
            } catch {
                throw TransferError.disk("读取 \(file.relativePath) 失败：\(error.localizedDescription)")
            }
            if chunk.isEmpty { break }
            try conn.sendChunk(chunk)
            sent += UInt64(chunk.count)
            stats.sentBytes = finishedBytes + Int64(sent)
            publish()
        }
        try conn.send(.fileEnd)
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

// MARK: - 本地信息

enum HostInfo {
    static var name: String {
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    }

    /// 所有非回环 IPv4 地址，按可用性排序（en 开头优先）。
    static func addresses() -> [String] {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            defer { ptr = p.pointee.ifa_next }
            let flags = Int32(p.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            guard let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let ifname = String(cString: p.pointee.ifa_name)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let err = getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            guard err == 0 else { continue }
            let ip = String(cString: host)
            if ip.hasPrefix("169.254.") { continue }
            let boost = (ifname.hasPrefix("en") || ifname.hasPrefix("bridge")) ? 0 : 1
            result.append("\(boost)|\(ifname):\(ip)")
        }
        return result.sorted().map { String($0.drop(while: { $0 != "|" }).dropFirst()) }
    }

    /// 仅 IP 部分。
    static func plainIPs() -> [String] {
        addresses().map { s in
            s.split(separator: ":", maxSplits: 1).last.map(String.init) ?? s
        }
    }
}
