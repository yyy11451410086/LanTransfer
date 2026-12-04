import SwiftUI
import AppKit

// MARK: - 主题

enum Theme {
    static let accent = Color(red: 0.22, green: 0.51, blue: 0.98)
    static let card = Color(nsColor: .controlBackgroundColor)
    static let subtle = Color.secondary
}

// MARK: - 根视图

struct RootView: View {
    @StateObject private var model = TransferModel()
    @State private var tab = 0

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let banner = model.banner {
                bannerView(banner)
            }
            ScrollView {
                VStack(spacing: 16) {
                    if tab == 0 {
                        SendView(model: model)
                    } else {
                        ReceiveView(model: model)
                    }
                    logView
                }
                .padding(18)
            }
            footer
        }
        .frame(minWidth: 720, minHeight: 620)
        .sheet(item: Binding(
            get: { model.pendingOffer.map(OfferWrapper.init) },
            set: { if $0 == nil { model.pendingOffer = nil } }
        )) { wrapper in
            OfferSheet(model: model, files: wrapper.files)
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "arrow.left.arrow.right.circle.fill")
                .font(.system(size: 26))
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text("局域网互传").font(.headline)
                Text("本机 IP")
                    .font(.caption2)
                    .foregroundStyle(Theme.subtle)
            }
            Button(action: { model.copyIP() }) {
                HStack(spacing: 6) {
                    Text(model.primaryIP).font(.system(.body, design: .monospaced)).bold()
                    Image(systemName: "doc.on.doc").font(.caption2)
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .help("点击复制 IP")
            Spacer()
            Picker("", selection: $tab) {
                Text("发送").tag(0)
                Text("接收").tag(1)
            }
            .pickerStyle(.segmented)
            .frame(width: 190)
            .disabled(model.busy)
            Button(action: { model.refreshIPs() }) {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("刷新 IP")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func bannerView(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: model.bannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(model.bannerIsError ? Color.orange : Color.green)
            Text(text)
                .font(.callout)
                .textSelection(.enabled)
            Spacer()
            Button { model.banner = nil } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .background((model.bannerIsError ? Color.orange : Color.green).opacity(0.1))
    }

    private var logView: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("日志", systemImage: "text.alignleft").font(.caption).foregroundStyle(Theme.subtle)
                Spacer()
                Button("打开保存文件夹") {
                    NSWorkspace.shared.open(model.saveDir)
                }
                .buttonStyle(.link)
                .font(.caption)
                Button("清空") { LogCenter.shared.clear(); model.logLines.removeAll() }
                    .buttonStyle(.link)
                    .font(.caption)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(model.logLines.enumerated()), id: \.offset) { i, line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(line.contains("⚠️") ? Color.orange : Theme.subtle)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(i)
                        }
                    }
                    .padding(6)
                }
                .frame(height: 130)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                .onChange(of: model.logLines.count) { _ in
                    if let last = model.logLines.indices.last {
                        withAnimation { proxy.scrollTo(last, anchor: .bottom) }
                    }
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            if model.listening {
                Circle().fill(Color.green).frame(width: 7, height: 7)
                Text("监听中 · 端口 \(Protocol_.port)").font(.caption).foregroundStyle(Theme.subtle)
            } else {
                Circle().fill(Color.gray.opacity(0.5)).frame(width: 7, height: 7)
                Text("未监听").font(.caption).foregroundStyle(Theme.subtle)
            }
            Spacer()
            Text("端口 \(Protocol_.port) · 双方需在同一局域网").font(.caption).foregroundStyle(Theme.subtle)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

// MARK: - 发送

struct SendView: View {
    @ObservedObject var model: TransferModel
    @State private var dragOver = false

    var body: some View {
        VStack(spacing: 14) {
            dropZone
            fileList
            targetRow
            if model.busy { progressBox }
            actionRow
        }
    }

    private var dropZone: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray.and.arrow.up.fill")
                .font(.system(size: 30))
                .foregroundStyle(Theme.accent)
            Text("把文件或文件夹拖到这里，或点击选择")
                .font(.callout)
            Button("选择文件") { model.pickFiles() }
                .buttonStyle(.borderedProminent)
                .disabled(model.busy)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(dragOver ? Theme.accent.opacity(0.15) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(dragOver ? Theme.accent : Color.gray.opacity(0.3),
                              style: StrokeStyle(lineWidth: dragOver ? 2 : 1, dash: [6]))
        )
        .onDrop(of: [.fileURL], isTargeted: $dragOver) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    DispatchQueue.main.async { model.add(urls: [url]) }
                }
            }
            return true
        }
        .contentShape(Rectangle())
        .onTapGesture { if !model.busy { model.pickFiles() } }
    }

    private var fileList: some View {
        VStack(spacing: 0) {
            if model.rootItems.isEmpty {
                Text("尚未选择文件")
                    .font(.caption)
                    .foregroundStyle(Theme.subtle)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(model.rootItems) { r in
                            HStack(spacing: 10) {
                                Image(systemName: r.isDirectory ? "folder.fill" : "doc.fill")
                                    .foregroundStyle(r.isDirectory ? Color.blue : Color.secondary)
                                    .frame(width: 16)
                                Text(r.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(r.isDirectory
                                     ? "\(r.itemCount) 项 · \(humanSize(r.totalSize))"
                                     : humanSize(r.totalSize))
                                    .font(.caption).foregroundStyle(Theme.subtle)
                                    .monospacedDigit()
                                Button { model.removeRoot(r.url) } label: {
                                    Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                                }
                                .buttonStyle(.borderless)
                                .disabled(model.busy)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: 170)
            }
            HStack {
                Text("共 \(model.rootItems.count) 项 · \(humanSize(model.totalSelectedSize))")
                    .font(.caption).foregroundStyle(Theme.subtle)
                Spacer()
                if !model.rootItems.isEmpty {
                    Button("清空") { model.clearFiles() }
                        .buttonStyle(.link).font(.caption)
                        .disabled(model.busy)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private var targetRow: some View {
        HStack(spacing: 10) {
            Text("对方 IP").font(.callout)
            TextField("例如 192.168.1.8", text: $model.targetIP)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .frame(width: 200)
                .disabled(model.busy)
            Menu {
                if model.localIPs.isEmpty {
                    Text("未检测到局域网地址")
                } else {
                    ForEach(model.localIPs, id: \.self) { ip in
                        Button(ip) { model.targetIP = ip }
                    }
                }
            } label: {
                Image(systemName: "chevron.down")
            }
            .menuStyle(.borderlessButton)
            .frame(width: 26)
            .help("从本机地址中选择（仅作参考）")
            Spacer()
        }
    }

    private var progressBox: some View {
        VStack(spacing: 8) {
            HStack {
                Text(model.sendStats.done ? "已完成" : "正在发送…")
                    .font(.callout).bold()
                Spacer()
                Text("\(humanSize(model.sendStats.sentBytes)) / \(humanSize(model.sendStats.totalBytes))")
                    .font(.callout).monospacedDigit()
            }
            if let name = model.sendStats.currentFile.isEmpty ? nil : model.sendStats.currentFile {
                Text(name).font(.caption).foregroundStyle(Theme.subtle)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ProgressView(value: progressFraction(model.sendStats))
                .progressViewStyle(.linear)
            HStack {
                if !model.sendStats.done {
                    Text(humanSpeed(model.sendStats.speed)).font(.caption).monospacedDigit()
                    Text("·").font(.caption).foregroundStyle(Theme.subtle)
                    Text("剩余 \(humanDuration(model.sendStats.eta))").font(.caption).foregroundStyle(Theme.subtle)
                }
                Spacer()
                Text(String(format: "%.1f%%", progressFraction(model.sendStats) * 100))
                    .font(.caption).monospacedDigit().foregroundStyle(Theme.subtle)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private var actionRow: some View {
        HStack {
            if !model.listening {
                Text("小提示：对方需要先在「接收」页打开监听")
                    .font(.caption).foregroundStyle(Theme.subtle)
            }
            Spacer()
            if model.busy {
                Button("取消") { model.cancelSend() }
                    .buttonStyle(.bordered)
            } else {
                Button {
                    model.startSending()
                } label: {
                    Label("开始发送", systemImage: "paperplane.fill")
                        .frame(minWidth: 110)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.files.isEmpty || model.targetIP.isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
    }

    private func progressFraction(_ s: TransferStats) -> Double {
        guard s.totalBytes > 0 else { return 0 }
        return min(1, max(0, Double(s.sentBytes) / Double(s.totalBytes)))
    }
}

// MARK: - 接收

struct ReceiveView: View {
    @ObservedObject var model: TransferModel

    var body: some View {
        VStack(spacing: 14) {
            listenCard
            saveCard
            if model.busy { receiveProgress }
        }
    }

    private var listenCard: some View {
        VStack(spacing: 12) {
            Image(systemName: model.listening ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash")
                .font(.system(size: 32))
                .foregroundStyle(model.listening ? Color.green : Color.gray)
            Text(model.listening ? "正在等待对方发送…" : "接收服务未开启")
                .font(.headline)
            Text(model.listening
                 ? "告诉对方这个 IP：\(model.primaryIP)，端口 \(Protocol_.port)"
                 : "点下面的按钮开始监听，再把本机 IP 告诉发送方")
                .font(.caption)
                .foregroundStyle(Theme.subtle)
                .multilineTextAlignment(.center)

            HStack(spacing: 12) {
                if model.listening {
                    Button {
                        model.toggleListening()
                    } label: {
                        Label("停止监听", systemImage: "stop.circle.fill")
                            .frame(minWidth: 110)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(model.busy)
                } else {
                    Button {
                        model.toggleListening()
                    } label: {
                        Label("开始监听", systemImage: "play.circle.fill")
                            .frame(minWidth: 110)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(model.busy)
                    .keyboardShortcut(.defaultAction)
                }

                if model.listening {
                    Button {
                        model.copyIP()
                    } label: {
                        Label("复制 IP", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 30)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private var saveCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "folder.fill").foregroundStyle(Color.blue)
            VStack(alignment: .leading, spacing: 1) {
                Text("保存到").font(.caption).foregroundStyle(Theme.subtle)
                Text(model.saveDir.path)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button("更改…") { model.pickSaveDir() }
                .buttonStyle(.bordered)
                .disabled(model.busy)
            Button {
                NSWorkspace.shared.open(model.saveDir)
            } label: {
                Image(systemName: "arrow.up.forward.app")
            }
            .buttonStyle(.borderless)
            .help("在 Finder 中打开")
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private var receiveProgress: some View {
        VStack(spacing: 8) {
            HStack {
                Text(model.receiveStats.done ? "接收完成" : "正在接收…").font(.callout).bold()
                Spacer()
                Text("\(humanSize(model.receiveStats.sentBytes)) / \(humanSize(model.receiveStats.totalBytes))")
                    .font(.callout).monospacedDigit()
            }
            if !model.receiveStats.currentFile.isEmpty {
                Text(model.receiveStats.currentFile)
                    .font(.caption).foregroundStyle(Theme.subtle)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ProgressView(value: progressFraction(model.receiveStats) ?? 0)
                .progressViewStyle(.linear)
            HStack {
                if model.receiveStats.speed > 0 {
                    Text(humanSpeed(model.receiveStats.speed)).font(.caption).monospacedDigit()
                }
                Spacer()
                if model.receiveStats.speed > 0 {
                    Text("剩余 \(humanDuration(model.receiveStats.eta))")
                        .font(.caption).foregroundStyle(Theme.subtle)
                }
                Button("取消") { model.cancelReceive() }
                    .buttonStyle(.borderless)
                    .font(.caption)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private func progressFraction(_ s: TransferStats) -> Double? {
        guard s.totalBytes > 0 else { return nil }
        return min(1, max(0, Double(s.sentBytes) / Double(s.totalBytes)))
    }
}

// MARK: - 接收时的文件选择

struct OfferWrapper: Identifiable {
    let files: [Receiver.RemoteFile]
    var id: Int { files.count * 31 + (files.first?.name.hashValue ?? 0) }
}

struct OfferSheet: View {
    @ObservedObject var model: TransferModel
    let files: [Receiver.RemoteFile]
    @State private var selected: Set<Int> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "tray.and.arrow.down.fill").foregroundStyle(Theme.accent)
                Text("对方要发送这些文件").font(.headline)
                Spacer()
                Button("全选") { selected = Set(0..<files.count) }
                    .buttonStyle(.link).font(.caption)
                Button("全不选") { selected = [] }
                    .buttonStyle(.link).font(.caption)
            }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(files.enumerated()), id: \.offset) { idx, f in
                        HStack(spacing: 8) {
                            Toggle("", isOn: Binding(
                                get: { selected.contains(idx) },
                                set: { on in
                                    if on { selected.insert(idx) } else { selected.remove(idx) }
                                }
                            ))
                            .toggleStyle(.checkbox)
                            .labelsHidden()
                            Image(systemName: f.isDirectory ? "folder.fill" : "doc.fill")
                                .foregroundStyle(f.isDirectory ? Color.blue : Color.secondary)
                            Text(f.name).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(f.isDirectory ? "文件夹" : humanSize(f.size))
                                .font(.caption).foregroundStyle(Theme.subtle).monospacedDigit()
                        }
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        Divider()
                    }
                }
            }
            .frame(height: 240)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
            HStack {
                Text("共 \(files.count) 项，已选 \(selected.count) 项")
                    .font(.caption).foregroundStyle(Theme.subtle)
                Spacer()
                Button("全部拒绝") {
                    model.decideOffer([])
                }
                .buttonStyle(.bordered)
                Button {
                    model.decideOffer(selected)
                } label: {
                    Text("接收所选")
                        .frame(minWidth: 90)
                }
                .buttonStyle(.borderedProminent)
                .disabled(selected.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 560)
        .onAppear { selected = Set(0..<files.count) }
    }
}
