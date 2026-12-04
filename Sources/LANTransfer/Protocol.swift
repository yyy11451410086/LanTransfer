import Foundation

// MARK: - 常量

enum Protocol_ {
    /// 默认端口。两端都必须一致。
    static let port: UInt16 = 7777
    /// 应用层协议版本，握手时不匹配直接拒绝。
    static let version: UInt8 = 1
    /// 每个数据块大小（加密后的密文长度 = 明文 + GCM tag）。
    static let chunkSize = 1 << 20 // 1 MiB
    /// hello 报文长度。
    static let helloLen = 1 + 1 + 256
    /// 发送方一次在途的数据块窗口，避免把 TCP 缓冲和内存打满。
    static let windowChunks = 16
}

enum MsgType: UInt8 {
    case hello     = 0x01
    case helloAck  = 0x02
    case offer     = 0x10   // 发送方 -> 接收方：我要发这些文件
    case accept    = 0x11   // 接收方 -> 发送方：这些文件要、这些不要
    case proceed   = 0x12   // 接收方 -> 发送方：可以开始发第 n 个文件了
    case fileStart = 0x20   // 发送方 -> 接收方：文件元数据, 后面跟数据块
    case chunk     = 0x22   // 发送方 -> 接收方：一块文件数据（密文）
    case fileEnd   = 0x21   // 发送方 -> 接收方：该文件数据结束
    case ack       = 0x30   // 接收方 -> 发送方：已落盘到 offset
    case resume    = 0x31   // 接收方 -> 发送方：从 offset 开始续传
    case end       = 0x40   // 发送方 -> 接收方：全部结束
    case done      = 0x41   // 接收方 -> 发送方：确认收到并已落盘
    case error     = 0x7F
}

// MARK: - 线格式编解码

/// 小端序整数。
struct LE {
    static func u32(_ v: UInt32) -> Data {
        var x = v.littleEndian
        return withUnsafeBytes(of: &x) { Data($0) }
    }
    static func u64(_ v: UInt64) -> Data {
        var x = v.littleEndian
        return withUnsafeBytes(of: &x) { Data($0) }
    }
    static func readU32(_ d: Data, _ o: inout Int) throws -> UInt32 {
        guard o + 4 <= d.count else { throw WireError.truncated }
        let v = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt32.self) }
        o += 4
        return UInt32(littleEndian: v)
    }
    static func readU64(_ d: Data, _ o: inout Int) throws -> UInt64 {
        guard o + 8 <= d.count else { throw WireError.truncated }
        let v = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt64.self) }
        o += 8
        return UInt64(littleEndian: v)
    }
    static func readBytes(_ d: Data, _ o: inout Int, _ n: Int) throws -> Data {
        guard o + n <= d.count else { throw WireError.truncated }
        let r = d.subdata(in: o..<(o + n))
        o += n
        return r
    }
}

enum WireError: LocalizedError {
    case truncated
    case badUTF8
    case tooLong(String)

    var errorDescription: String? {
        switch self {
        case .truncated: return "数据包不完整"
        case .badUTF8: return "文本编码无效"
        case .tooLong(let f): return "字段 \(f) 过长"
        }
    }
}

/// 简单的 TLV 构建器，用于可变长度报文。
struct FrameWriter {
    static func make(_ type: MsgType, _ build: (inout Body) -> Void) -> Data {
        var body = Body()
        build(&body)
        guard body.ok else { return Data() }
        var out = Data(capacity: body.data.count + 3)
        out.append(type.rawValue)
        let n = UInt16(clamping: body.data.count).littleEndian
        withUnsafeBytes(of: n) { out.append(contentsOf: $0) }
        out.append(body.data)
        return out
    }

    /// 帧体：字符串一律 UTF-8 + u32 长度前缀。
    struct Body {
        fileprivate(set) var data = Data(capacity: 256)
        fileprivate var ok = true

        mutating func string(_ s: String) {
            let b = Data(s.utf8)
            guard b.count <= Int(UInt32.max) else { ok = false; return }
            data.append(LE.u32(UInt32(b.count)))
            data.append(b)
        }
        mutating func u32(_ v: UInt32) {
            data.append(LE.u32(v))
        }
        mutating func u64(_ v: UInt64) {
            data.append(LE.u64(v))
        }
        mutating func bool(_ v: Bool) {
            data.append(v ? 1 : 0)
        }
        mutating func bytes(_ b: Data) {
            data.append(b)
        }
    }
}

/// 帧体解析器，与 FrameWriter.Body 对应。
struct FrameReader {
    let d: Data
    var o: Int = 0

    init(_ d: Data) { self.d = d }

    mutating func string() throws -> String {
        let n = Int(try LE.readU32(d, &o))
        guard n <= 1 << 22 else { throw WireError.tooLong("string") }
        let b = try LE.readBytes(d, &o, n)
        guard let s = String(data: b, encoding: .utf8) else { throw WireError.badUTF8 }
        return s
    }
    mutating func u32() throws -> UInt32 { try LE.readU32(d, &o) }
    mutating func u64() throws -> UInt64 { try LE.readU64(d, &o) }
    mutating func bool() throws -> Bool {
        let b = try LE.readBytes(d, &o, 1)
        return b[0] != 0
    }
    mutating func bytes(_ n: Int) throws -> Data { try LE.readBytes(d, &o, n) }
}

// MARK: - 数据模型

struct FileItem: Identifiable, Hashable {
    let id = UUID()
    let url: URL
    /// 相对路径（用 / 分隔）。单文件就是文件名，目录项则是 "目录名/子文件"。
    let relativePath: String
    let isDirectory: Bool
    let size: Int64
    let modified: Date?

    var name: String { (relativePath as NSString).lastPathComponent }

    func hash(into hasher: inout Hasher) { hasher.combine(relativePath) }
    static func == (a: FileItem, b: FileItem) -> Bool { a.relativePath == b.relativePath }

    static func make(from url: URL) -> FileItem? {
        expand([url]).first
    }

    /// 展开成待发送的扁平列表：目录本身作为一项（用于建目录），
    /// 目录内每个文件/子目录也各占一项，携带相对路径。
    static func expand(_ urls: [URL]) -> [FileItem] {
        let fm = FileManager.default
        var out: [FileItem] = []
        var seen = Set<String>()

        func attrs(_ u: URL) -> (Bool, Int64, Date?) {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { return (false, 0, nil) }
            let a = try? fm.attributesOfItem(atPath: u.path)
            let size = (a?[.size] as? NSNumber)?.int64Value ?? 0
            return (isDir.boolValue, isDir.boolValue ? 0 : size, a?[.modificationDate] as? Date)
        }

        func add(_ u: URL, _ rel: String) {
            guard !rel.isEmpty, !seen.contains(rel) else { return }
            let (isDir, size, mod) = attrs(u)
            if !isDir && size == 0 && !fm.fileExists(atPath: u.path) { return }
            seen.insert(rel)
            out.append(FileItem(url: u, relativePath: rel, isDirectory: isDir, size: size, modified: mod))
        }

        for u in urls {
            let (isDir, _, _) = attrs(u)
            let rootName = u.lastPathComponent.isEmpty ? "未命名" : u.lastPathComponent
            add(u, rootName)
            guard isDir else { continue }
            // 递归展开；用路径长度保证父目录先于子项
            var stack: [(URL, String)] = [(u, rootName)]
            while let (dir, prefix) = stack.popLast() {
                let children = (try? fm.contentsOfDirectory(at: dir,
                                                            includingPropertiesForKeys: [.isDirectoryKey],
                                                            options: [])) ?? []
                for c in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    if c.lastPathComponent == ".DS_Store" { continue }
                    let rel = prefix + "/" + c.lastPathComponent
                    add(c, rel)
                    let (childIsDir, _, _) = attrs(c)
                    if childIsDir { stack.append((c, rel)) }
                }
            }
        }
        return out
    }
}

// MARK: - 人类可读格式

func humanSize(_ bytes: Int64) -> String {
    let units = ["B", "KB", "MB", "GB", "TB"]
    var v = Double(bytes)
    var i = 0
    while v >= 1024, i < units.count - 1 {
        v /= 1024
        i += 1
    }
    if i == 0 { return "\(Int(v)) \(units[i])" }
    return String(format: v < 10 ? "%.2f %@" : "%.1f %@", v, units[i])
}

func humanSpeed(_ bytesPerSec: Double) -> String {
    guard bytesPerSec > 0 else { return "—" }
    return humanSize(Int64(bytesPerSec)) + "/s"
}

func humanDuration(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds > 0 else { return "—" }
    if seconds < 60 { return "\(Int(seconds.rounded())) 秒" }
    let m = Int(seconds) / 60
    let s = Int(seconds) % 60
    if m < 60 { return "\(m) 分 \(s) 秒" }
    let h = m / 60
    return "\(h) 小时 \(m % 60) 分"
}

func sandboxSafeName(_ name: String) -> String {
    var s = name
    let bad = CharacterSet(charactersIn: "/\\:*?\"<>|\u{0}")
    s = s.components(separatedBy: bad).joined(separator: "_")
    if s.isEmpty { s = "未命名" }
    return s
}
