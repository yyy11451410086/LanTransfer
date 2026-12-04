import Foundation

/// 全局日志。UI 订阅这里，后台线程随时可写。
final class LogCenter {
    static let shared = LogCenter()

    private let lock = NSLock()
    private var lines: [String] = []
    private var observers: [(Int, String) -> Void] = []

    private let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    func log(_ s: String) {
        let line = "\(fmt.string(from: Date()))  \(s)"
        lock.lock()
        lines.append(line)
        if lines.count > 500 { lines.removeFirst(lines.count - 500) }
        let obs = observers
        lock.unlock()
        for o in obs { o(0, line) }
    }

    func error(_ s: String) {
        let line = "\(fmt.string(from: Date()))  ⚠️ \(s)"
        lock.lock()
        lines.append(line)
        if lines.count > 500 { lines.removeFirst(lines.count - 500) }
        let obs = observers
        lock.unlock()
        for o in obs { o(1, line) }
    }

    func snapshot() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return lines
    }

    @discardableResult
    func observe(_ f: @escaping (Int, String) -> Void) -> Int {
        lock.lock()
        let id = observers.count
        observers.append(f)
        lock.unlock()
        f(0, "")
        return id
    }

    func clear() {
        lock.lock(); lines.removeAll(); lock.unlock()
    }
}
