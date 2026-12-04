import Foundation
import CryptoKit

// MARK: - 错误

enum TransferError: LocalizedError {
    case protocolViolation(String)
    case connectionClosed
    case rejected(String)
    case cancelled
    case crypto
    case io(String)
    case disk(String)

    var errorDescription: String? {
        switch self {
        case .protocolViolation(let m): return "数据格式错误：\(m)"
        case .connectionClosed: return "对方已断开连接"
        case .rejected(let m): return "对方拒绝：\(m)"
        case .cancelled: return "已取消"
        case .crypto: return "解密校验失败（文件已分块加密并带 16 字节校验标签，损坏会立即报警）"
        case .io(let m): return "网络读写失败：\(m)"
        case .disk(let m): return "磁盘写入失败：\(m)"
        }
    }
}

// MARK: - 连接

/// 一条已建立的 TCP 连接。
/// 帧格式：type(1) + u16 小端长度 + 密文体；密文体 = AES-GCM 密文 + 16 字节 tag。
/// 数据块额外先写 u32 明长（便于接收方预分配），然后才是密文。
final class Conn {
    let fd: Int32
    private var key: SymmetricKey
    private let rlock = NSLock()
    private var closed = false

    init(fd: Int32, key: SymmetricKey) {
        self.fd = fd
        self.key = key
        Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &zeroInt, socklen_t(MemoryLayout<Int32>.size))
        Darwin.setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &oneInt, socklen_t(MemoryLayout<Int32>.size))
    }

    /// 握手后切换到会话密钥。必须在任何加密帧收发之前调用。
    func rekey(_ newKey: SymmetricKey) { key = newKey }

    func close() {
        rlock.lock()
        if !closed {
            closed = true
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        rlock.unlock()
    }

    var isClosed: Bool { rlock.lock(); defer { rlock.unlock() }; return closed }

    // MARK: 底层读写

    func readN(_ n: Int) throws -> Data {
        guard n >= 0 else { throw TransferError.protocolViolation("负长度") }
        var out = Data(count: n)
        var got = 0
        while got < n {
            let r: Int = out.withUnsafeMutableBytes { buf in
                Darwin.recv(fd, buf.baseAddress!.advanced(by: got), n - got, 0)
            }
            if r == 0 { throw TransferError.connectionClosed }
            if r < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { continue }
                throw TransferError.io(String(cString: strerror(errno)))
            }
            got += r
        }
        return out
    }

    func writeAll(_ d: Data) throws {
        guard !d.isEmpty else { return }
        try d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var sent = 0
            while sent < raw.count {
                let r = Darwin.send(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent, 0)
                if r < 0 {
                    if errno == EINTR { continue }
                    throw TransferError.io(String(cString: strerror(errno)))
                }
                sent += r
            }
        }
    }

    // MARK: 帧

    /// 大数据块专用：type(1) + u32 长度 + 明文。块最大 1 MiB，u16 放不下。
    func writeLarge(_ type: MsgType, _ plain: Data) throws {
        let ct = try encrypt(plain)
        var frame = Data(capacity: ct.count + 5)
        frame.append(type.rawValue)
        frame.append(LE.u32(UInt32(ct.count)))
        frame.append(ct)
        try writeAll(frame)
    }

    /// 读 u32 长度帧（大数据块）。
    func recvLarge() throws -> (MsgType, Data) {
        let head = try readN(5)
        guard let t = MsgType(rawValue: head[0]) else {
            throw TransferError.protocolViolation("未知报文 0x\(String(head[0], radix: 16))")
        }
        var off = 1
        let len = Int(try LE.readU32(head, &off))
        guard len >= 28, len <= Protocol_.chunkSize + 64 else {
            throw TransferError.protocolViolation("块长度 \(len) 异常")
        }
        let ct = try readN(len)
        return (t, try decrypt(ct))
    }

    /// 明文帧（仅握手用）。握手阶段两端还没有共同密钥，必须明文传输。
    func sendPlain(_ type: MsgType, _ build: (inout FrameWriter.Body) -> Void = { _ in }) throws {
        // FrameWriter.make 已返回完整的 type + len + body，直接发
        let frame = FrameWriter.make(type, build)
        guard !frame.isEmpty else { throw TransferError.protocolViolation("报文过大") }
        try writeAll(frame)
    }

    /// 读明文帧。
    func recvPlain() throws -> (MsgType, Data) {
        let head = try readN(3)
        guard let t = MsgType(rawValue: head[0]) else {
            throw TransferError.protocolViolation("未知报文 0x\(String(head[0], radix: 16))")
        }
        let len = Int(head[1]) | (Int(head[2]) << 8)
        return (t, try readN(len))
    }

    func send(_ type: MsgType, _ build: (inout FrameWriter.Body) -> Void = { _ in }) throws {
        let plainBody = FrameWriter.make(type, build)
        guard !plainBody.isEmpty else { throw TransferError.protocolViolation("报文过大") }
        // 去掉前 3 字节帧头，只加密 body
        let bodyOnly = plainBody.dropFirst(3)
        let ct = try encrypt(Data(bodyOnly))
        guard ct.count <= Int(UInt16.max) else { throw TransferError.protocolViolation("报文过大") }
        var frame = Data(capacity: ct.count + 3)
        frame.append(type.rawValue)
        var len = UInt16(ct.count).littleEndian
        withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        frame.append(ct)
        try writeAll(frame)
    }

    /// 读下一帧：返回类型、明文体。
    func recv() throws -> (MsgType, Data) {
        let head = try readN(3)
        guard let t = MsgType(rawValue: head[0]) else {
            throw TransferError.protocolViolation("未知报文 0x\(String(head[0], radix: 16))")
        }
        let len = Int(head[1]) | (Int(head[2]) << 8)
        if t == .error {
            let plain = try decrypt(try readN(len))
            var r = FrameReader(plain)
            throw TransferError.rejected((try? r.string()) ?? "未知原因")
        }
        return (t, try decrypt(try readN(len)))
    }

    private func decrypt(_ ct: Data) throws -> Data {
        // combined 最小长度 = 12 nonce + 0 明文 + 16 tag
        guard ct.count >= 28 else { throw TransferError.crypto }
        do {
            let box = try AES.GCM.SealedBox(combined: ct)
            return try AES.GCM.open(box, using: key)
        } catch { throw TransferError.crypto }
    }

    /// 使用 AES-GCM，输出完整 combined（12B nonce + 密文 + 16B tag）。
    private func encrypt(_ plain: Data) throws -> Data {
        let box = try AES.GCM.seal(plain, using: key)
        guard let combined = box.combined else { throw TransferError.crypto }
        return combined
    }

    /// 读数据块：返回明文。
    func recvChunk() throws -> Data {
        let (t, payload) = try recvLarge()
        guard t == .chunk else { throw TransferError.protocolViolation("期望数据块") }
        return payload
    }

    /// 通用读帧：数据块走 u32 长度，其余走 u16 长度。
    /// 返回类型和明文；数据块明文直接是文件内容。
    func recvAny() throws -> (MsgType, Data) {
        // 先读 5 字节，若是 chunk 则前 1+4 都用上；否则把后 2 字节当作长度、多读的 2 字节要“退回”。
        // 为避免退回复杂度，这里统一先读 1 字节类型，再按类型决定后续头部宽度。
        let t0 = try readN(1)
        guard let t = MsgType(rawValue: t0[0]) else {
            throw TransferError.protocolViolation("未知报文 0x\(String(t0[0], radix: 16))")
        }
        if t == .chunk {
            let lb = try readN(4)
            var o = 0
            let len = Int(try LE.readU32(lb, &o))
            guard len >= 28, len <= Protocol_.chunkSize + 64 else {
                throw TransferError.protocolViolation("块长度 \(len) 异常")
            }
            return (t, try decrypt(try readN(len)))
        }
        let lb = try readN(2)
        let len = Int(lb[0]) | (Int(lb[1]) << 8)
        let ct = try readN(len)
        if t == .error {
            var r = FrameReader(try decrypt(ct))
            throw TransferError.rejected((try? r.string()) ?? "未知原因")
        }
        return (t, try decrypt(ct))
    }

    func sendChunk(_ plain: Data) throws {
        try writeLarge(.chunk, plain)
    }
}

private var zeroInt: Int32 = 0
private var oneInt: Int32 = 1

// MARK: - TCP 监听 / 连接

final class TCPServer {
    private(set) var fd: Int32 = -1
    private var stopped = false

    func start(port: UInt16, onAccept: @escaping (Int32) -> Void) throws {
        let s = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { throw TransferError.io("无法创建套接字") }
        var yes: Int32 = 1
        Darwin.setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY.bigEndian
        let bindOK = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindOK == 0 else {
            let e = String(cString: strerror(errno))
            Darwin.close(s)
            throw TransferError.io("端口 \(port) 绑定失败：\(e)")
        }
        guard Darwin.listen(s, 16) == 0 else {
            Darwin.close(s)
            throw TransferError.io("监听失败")
        }
        fd = s
        let thread = Thread { [weak self] in
            while let self, !self.stopped {
                var ca = sockaddr_in()
                var clen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let c = withUnsafeMutablePointer(to: &ca) { p in
                    p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(s, $0, &clen)
                    }
                }
                if c < 0 {
                    if errno == EINTR { continue }
                    if self.stopped { break }
                    continue
                }
                onAccept(c)
            }
        }
        thread.stackSize = 512 * 1024
        thread.start()
    }

    func stop() {
        stopped = true
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
            fd = -1
        }
    }
}

func tcpConnect(host: String, port: UInt16, timeout: Double = 8) throws -> Int32 {
    var hints = addrinfo()
    hints.ai_family = AF_INET
    hints.ai_socktype = SOCK_STREAM
    var res: UnsafeMutablePointer<addrinfo>?
    let rc = getaddrinfo(host, String(port), &hints, &res)
    guard rc == 0, let info = res else { throw TransferError.io("无法解析地址 \(host)") }
    defer { freeaddrinfo(res) }
    var lastErr = "无法连接"
    var p: UnsafeMutablePointer<addrinfo>? = info
    while let cur = p {
        let s = Darwin.socket(cur.pointee.ai_family, cur.pointee.ai_socktype, 0)
        if s >= 0 {
            var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
            Darwin.setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            Darwin.setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            if Darwin.connect(s, cur.pointee.ai_addr, cur.pointee.ai_addrlen) == 0 {
                // 连上后取消超时
                tv = timeval(tv_sec: 0, tv_usec: 0)
                Darwin.setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                Darwin.setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                return s
            }
            lastErr = String(cString: strerror(errno))
            Darwin.close(s)
        }
        p = cur.pointee.ai_next
    }
    throw TransferError.io("连接 \(host):\(port) 失败：\(lastErr)")
}
