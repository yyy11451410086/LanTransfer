import Foundation
import SwiftUI
import AppKit
import CryptoKit

enum Role {
    case idle, sending, receiving
}

/// UI 状态集中在这里；所有网络工作都在后台线程，回调切回主线程更新。
@MainActor
final class TransferModel: ObservableObject {
    // 发送
    @Published var files: [FileItem] = []
    @Published var targetIP: String = ""
    @Published var sendStats = TransferStats()
    // 接收
    @Published var listening: Bool = false
    @Published var saveDir: URL
    @Published var receiveStats = TransferStats()
    @Published var pendingOffer: [Receiver.RemoteFile]?
    // 通用
    @Published var logLines: [String] = []
    @Published var localIPs: [String] = []
    @Published var busy: Bool = false
    @Published var banner: String?
    @Published var bannerIsError = false

    private var server: TCPServer?
    private var activeSession: Session?
    private var activeConn: Conn?
    private var offerGate: CheckedContinuation<Set<Int>, Never>?
    private let defaults = UserDefaults.standard

    init() {
        let dl = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        saveDir = dl
        refreshIPs()
        if let p = defaults.string(forKey: "saveDir") {
            saveDir = URL(fileURLWithPath: p)
        }
        if let ip = defaults.string(forKey: "targetIP"), !ip.isEmpty {
            targetIP = ip
        }
        LogCenter.shared.observe { [weak self] _, line in
            guard !line.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                self.logLines.append(line)
                if self.logLines.count > 400 { self.logLines.removeFirst(self.logLines.count - 400) }
            }
        }
    }

    // MARK: - IP

    func refreshIPs() {
        let ips = HostInfo.plainIPs()
        localIPs = ips
        if targetIP.isEmpty, let first = ips.first { targetIP = first }
    }

    var primaryIP: String {
        localIPs.first(where: { $0.hasPrefix("192.168.") })
            ?? localIPs.first(where: { $0.hasPrefix("10.") || $0.hasPrefix("172.") })
            ?? localIPs.first
            ?? "未连接网络"
    }

    func copyIP() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(primaryIP, forType: .string)
        flash("已复制 IP：\(primaryIP)", error: false)
    }

    // MARK: - 选择文件

    func pickFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "添加"
        panel.message = "选择要发送的文件或文件夹"
        if panel.runModal() == .OK { add(urls: panel.urls) }
    }

    func pickSaveDir() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "选择"
        panel.message = "选择接收文件保存的位置"
        if panel.runModal() == .OK, let u = panel.url {
            saveDir = u
            defaults.set(u.path, forKey: "saveDir")
        }
    }

    /// 选择的是顶层条目（文件或文件夹），内部递归展开由 FileItem.expand 完成；
    /// 这里只记录顶层项，界面上显示简洁，发送时再展开。
    @Published var roots: [URL] = []

    func add(urls: [URL]) {
        for u in urls where !roots.contains(where: { $0.path == u.path }) {
            roots.append(u)
        }
        recomputeFiles()
    }

    func removeRoot(_ u: URL) {
        roots.removeAll { $0.path == u.path }
        recomputeFiles()
    }

    func clearFiles() {
        roots.removeAll()
        recomputeFiles()
    }

    private func recomputeFiles() {
        files = FileItem.expand(roots)
        sendStats = TransferStats()
    }

    /// 顶层条目（用于列表展示）。
    struct RootItem: Identifiable {
        let id = UUID()
        let url: URL
        let isDirectory: Bool
        let itemCount: Int
        let totalSize: Int64
    }

    var rootItems: [RootItem] {
        roots.map { u in
            let sub = files.filter { $0.relativePath == u.lastPathComponent || $0.relativePath.hasPrefix(u.lastPathComponent + "/") }
            return RootItem(url: u,
                            isDirectory: sub.contains { $0.isDirectory },
                            itemCount: sub.count,
                            totalSize: sub.reduce(0) { $0 + $1.size })
        }
    }

    var totalSelectedSize: Int64 { files.reduce(0) { $0 + $1.size } }

    // MARK: - 发送

    func startSending() {
        guard !files.isEmpty, !busy else { return }
        let text = targetIP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { flash("请先填写对方的 IP", error: true); return }
        defaults.set(text, forKey: "targetIP")
        let items = files
        busy = true
        sendStats = TransferStats(totalBytes: totalSelectedSize)
        banner = nil

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var c: Conn?
            do {
                let fd = try tcpConnect(host: text, port: Protocol_.port)
                let conn = Conn(fd: fd, key: SymmetricKey(size: .bits128))
                c = conn
                let sender = Sender(conn: conn, files: items) { stats in
                    DispatchQueue.main.async { self?.sendStats = stats }
                }
                DispatchQueue.main.async {
                    self?.activeSession = sender.session
                    self?.activeConn = conn
                }
                try sender.run()
                DispatchQueue.main.async {
                    self?.flash("发送完成 ✅", error: false)
                    self?.endBusy()
                }
            } catch {
                let msg = error.localizedDescription
                LogCenter.shared.error(msg)
                DispatchQueue.main.async {
                    self?.flash(msg, error: true)
                    self?.endBusy()
                }
            }
            c?.close()
        }
    }

    func cancelSend() {
        activeSession?.cancel()
        activeConn?.close()
    }

    private func endBusy() {
        busy = false
        activeSession = nil
        activeConn = nil
    }

    // MARK: - 接收

    func toggleListening() {
        listening ? stopListening() : startListening()
    }

    private func startListening() {
        guard !busy else { flash("正在传输中，结束后再开监听", error: true); return }
        let srv = TCPServer()
        do {
            try srv.start(port: Protocol_.port) { [weak self] fd in
                DispatchQueue.main.async {
                    if let self { self.handleIncoming(fd: fd) } else { Darwin.close(fd) }
                }
            }
            server = srv
            listening = true
            banner = nil
            LogCenter.shared.log("开始监听 \(primaryIP):\(Protocol_.port)")
        } catch {
            flash(error.localizedDescription, error: true)
        }
    }

    private func stopListening() {
        server?.stop()
        server = nil
        listening = false
        LogCenter.shared.log("已停止监听")
    }

    private func handleIncoming(fd: Int32) {
        guard !busy else {
            Darwin.close(fd)
            LogCenter.shared.error("已有传输在进行，拒绝了这个连接")
            return
        }
        busy = true
        receiveStats = TransferStats()
        banner = nil
        let dir = saveDir

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let conn = Conn(fd: fd, key: SymmetricKey(size: .bits128))
            let receiver = Receiver(
                conn: conn,
                saveDir: dir,
                onOffer: { [weak self] remote in
                    guard let self else { return Set(0..<remote.count) }
                    return await self.askUserWhichFiles(remote)
                },
                onProgress: { stats in
                    DispatchQueue.main.async { self?.receiveStats = stats }
                }
            )
            DispatchQueue.main.async {
                self?.activeSession = receiver.session
                self?.activeConn = conn
            }
            Task {
                var outcome: String? = nil
                do {
                    try await receiver.run()
                } catch {
                    outcome = error.localizedDescription
                    LogCenter.shared.error(error.localizedDescription)
                }
                conn.close()
                let folder = dir.lastPathComponent
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if let outcome {
                        self.flash("接收失败：\(outcome)", error: true)
                    } else {
                        self.flash("接收完成 ✅ 已存到 \(folder)", error: false)
                    }
                    self.endBusy()
                }
            }
        }
    }

    private func askUserWhichFiles(_ remote: [Receiver.RemoteFile]) async -> Set<Int> {
        await withCheckedContinuation { cont in
            offerGate = cont
            pendingOffer = remote
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func decideOffer(_ chosen: Set<Int>) {
        pendingOffer = nil
        let g = offerGate
        offerGate = nil
        g?.resume(returning: chosen)
    }

    func cancelReceive() {
        activeSession?.cancel()
        activeConn?.close()
        // 若正卡在“选择文件”弹窗，直接以空选择恢复，让对方结束
        if pendingOffer != nil || offerGate != nil {
            decideOffer([])
        }
    }

    // MARK: - 提示

    func flash(_ text: String, error: Bool) {
        banner = text
        bannerIsError = error
        guard !error else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            if self?.banner == text { self?.banner = nil }
        }
    }
}
