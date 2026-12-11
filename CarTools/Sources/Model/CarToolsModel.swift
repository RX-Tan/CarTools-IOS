import Foundation
import UIKit

/// 界面状态与业务动作。所有网络动作都在后台队列执行，
/// 状态统一回主线程更新，避免 SwiftUI 视图在非主线程被改动。
final class CarToolsModel: ObservableObject {

    enum StatusKind {
        case idle, working, success, failure
    }

    @Published var statusTitle = "未连接"
    @Published var statusDetail = "点「连接车机」自动查找"
    @Published var statusKind: StatusKind = .idle
    @Published var logText = ""
    @Published var busy = false
    @Published var alertMessage: String?

    private var connection: ShellChannel?
    private var crypto: AdbCrypto?
    private let workQueue = DispatchQueue(label: "cartools.work")

    private let lastAddressKey = "last_address"

    var versionText: String {
        let value = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.01"
        return "v" + value
    }

    // MARK: - 连接

    func connect() {
        let remembered = UserDefaults.standard.string(forKey: lastAddressKey)
        let candidates = remembered.map { [ $0 ] } ?? []
        if candidates.isEmpty {
            status(title: "还未记录地址", detail: "可用「拍照识别」或「手动地址」先连一次", kind: .failure)
            return
        }
        connect(addresses: candidates)
    }

    func connect(addresses: [String]) {
        guard !busy else { return }
        busy = true
        status(title: "正在连接…", detail: addresses.joined(separator: " / "), kind: .working)
        log("开始连接，共 \(addresses.count) 条候选")

        workQueue.async { [weak self] in
            guard let self = self else { return }
            var targets: [(String, UInt16)] = []
            for raw in addresses {
                targets.append(contentsOf: self.expand(raw))
            }
            self.log("候选展开为 \(targets.count) 个")

            for target in targets {
                self.log("尝试 \(target.0)（先 Telnet 23，再 ADB \(target.1)）")
                if let telnet = self.tryTelnet(host: target.0, port: TelnetClient.defaultPort) {
                    self.connection = telnet
                    UserDefaults.standard.set(target.0, forKey: self.lastAddressKey)
                    self.finish(title: "已连接", detail: "\(target.0) · Telnet", kind: .success)
                    self.log("✓ Telnet 通道连接成功 \(target.0)")
                    return
                }
                if let adb = self.tryAdb(host: target.0, port: target.1) {
                    self.connection = adb
                    UserDefaults.standard.set(target.0, forKey: self.lastAddressKey)
                    self.finish(title: "已连接", detail: "\(target.0) · ADB", kind: .success)
                    self.log("✓ ADB 通道连接成功 \(target.0):\(target.1)")
                    return
                }
            }
            self.finish(title: "连接失败", detail: "两条通道都没连上", kind: .failure)
        }
    }

    /// 先试 telnet 调试口：不需要授权弹窗
    private func tryTelnet(host: String, port: UInt16) -> TelnetClient? {
        let candidate = TelnetClient()
        candidate.onLog = { [weak self] message in self?.log(message) }
        do {
            try candidate.connect(host: host, port: port, timeoutMs: 3000)
            let probe = try candidate.exec("echo CT_PROBE_OK", timeoutMs: 6000)
            if !probe.contains("CT_PROBE_OK") {
                candidate.close()
                log("23 端口有服务但不是 shell，跳过")
                return nil
            }
            return candidate
        } catch {
            candidate.close()
            log("Telnet 通道不可用：\(error.localizedDescription)")
            return nil
        }
    }

    /// telnet 不通再退回 adb
    private func tryAdb(host: String, port: UInt16) -> AdbConnection? {
        guard let crypto = loadCrypto() else {
            log("RSA 密钥不可用，跳过 ADB 通道")
            return nil
        }
        let candidate = AdbConnection()
        candidate.onLog = { [weak self] message in self?.log(message) }
        candidate.onAuthRequired = { [weak self] in
            self?.status(title: "请在车机上点「允许」",
                         detail: "首次连接需要授权调试", kind: .working)
        }
        do {
            try candidate.connect(host: host, port: port, crypto: crypto, timeoutMs: 5000)
            return candidate
        } catch {
            log("ADB 通道不可用：\(error.localizedDescription)")
            candidate.close()
            return nil
        }
    }

    /// 链路本地地址必须带接口名，屏幕上不会显示，所以按本机接口逐个展开
    private func expand(_ raw: String) -> [(String, UInt16)] {
        var host = raw
        var port: UInt16 = 5555
        if let at = raw.lastIndex(of: "@") {
            host = String(raw[raw.startIndex..<at])
            if let value = UInt16(raw[raw.index(after: at)...]) {
                port = value
            }
        }
        var result: [(String, UInt16)] = []
        let lower = host.lowercased()
        if lower.hasPrefix("fe80:") && !host.contains("%") {
            for name in InterfaceScanner.names() {
                result.append(("\(host)%\(name)", port))
            }
        }
        result.append((host, port))
        return result
    }

    private func loadCrypto() -> AdbCrypto? {
        if let crypto = crypto { return crypto }
        let directory = FileManager.default.urls(for: .applicationSupportDirectory,
                                                 in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: directory,
                                                 withIntermediateDirectories: true)
        let created = AdbCrypto.loadOrCreate(directory: directory)
        crypto = created
        return created
    }

    private func finish(title: String, detail: String, kind: StatusKind) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.busy = false
            self.statusTitle = title
            self.statusDetail = detail
            self.statusKind = kind
        }
    }

    // MARK: - 命令

    func runCommand(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let connection = connection, connection.isConnected else {
            alertMessage = "请先连接车机"
            return
        }
        workQueue.async { [weak self] in
            guard let self = self else { return }
            self.log("$ " + trimmed)
            do {
                let output = try connection.exec(trimmed, timeoutMs: 15000)
                self.log(output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                         ? "（无输出）" : output)
            } catch {
                self.log("执行失败：\(error.localizedDescription)")
            }
        }
    }

    /// 一键写入 ADB 开关属性，写完回读校验
    func enableAdbSwitch() {
        guard let connection = connection, connection.isConnected else {
            alertMessage = "请先连接车机"
            return
        }
        let property = "persist.service.adb.button.visible"
        workQueue.async { [weak self] in
            guard let self = self else { return }
            do {
                let before = try connection.exec("getprop " + property, timeoutMs: 8000)
                self.log("当前 \(property) = \(before.trimmingCharacters(in: .whitespacesAndNewlines))")
                self.log("$ setprop \(property) ON")
                _ = try connection.exec("setprop \(property) ON", timeoutMs: 10000)
                let after = try connection.exec("getprop " + property, timeoutMs: 8000)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                self.log("写入后 = \(after)")
                if after.uppercased() == "ON" || after == "1" {
                    self.finish(title: "ADB 开关已开启", detail: "去车机开发者选项查看",
                                kind: .success)
                } else {
                    self.finish(title: "写入没生效", detail: "属性被系统拒绝，需要更高权限",
                                kind: .failure)
                }
            } catch {
                self.log("执行失败：\(error.localizedDescription)")
                self.finish(title: "开启失败", detail: error.localizedDescription, kind: .failure)
            }
        }
    }

    // MARK: - 安装

    func install(fileURL: URL) {
        guard let connection = connection, connection.isConnected else {
            alertMessage = "请先连接车机"
            return
        }
        let remote = "/data/local/tmp/cartools_install.apk"
        workQueue.async { [weak self] in
            guard let self = self else { return }
            let accessed = fileURL.startAccessingSecurityScopedResource()
            defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }
            do {
                if let telnet = connection as? TelnetClient {
                    self.log("Telnet 通道：用 base64 分块推送到车机")
                    var lastTelnetLog: Int64 = 0
                    try telnet.pushFile(fileURL, remote: remote) { sent, total in
                        if sent - lastTelnetLog >= 4 * 1024 * 1024 || sent == total {
                            lastTelnetLog = sent
                            self.log("上传 \(sent / 1024) / \(total / 1024) KB")
                        }
                    }
                } else if let adb = connection as? AdbConnection {
                    let sync = AdbSync(connection: adb)
                    var lastLog: Int64 = 0
                    try sync.push(fileURL: fileURL, remotePath: remote) { sent, total in
                        if sent - lastLog >= 4 * 1024 * 1024 || sent == total {
                            lastLog = sent
                            self.log("上传 \(sent / 1024) / \(total / 1024) KB")
                        }
                    }
                } else {
                    throw CTError("当前通道不支持安装，请先连接车机")
                }
                self.log("上传完成，开始安装…")
                let output = try connection.exec("pm install -r " + remote, timeoutMs: 30000)
                self.log(output.trimmingCharacters(in: .whitespacesAndNewlines))
                _ = try? connection.exec("rm -f " + remote, timeoutMs: 8000)
                if output.lowercased().contains("success") {
                    self.finish(title: "安装成功", detail: fileURL.lastPathComponent, kind: .success)
                } else {
                    self.finish(title: "安装失败", detail: output, kind: .failure)
                }
            } catch {
                self.log("安装失败：\(error.localizedDescription)")
                self.finish(title: "安装失败", detail: error.localizedDescription, kind: .failure)
            }
        }
    }

    // MARK: - OCR

    func handleCaptured(_ image: UIImage) {
        status(title: "正在识别地址…", detail: "从照片中提取 IPv6", kind: .working)
        AddressOCR.recognize(image) { [weak self] outcome in
            guard let self = self else { return }
            if outcome.addresses.isEmpty {
                let preview = String(outcome.rawText.prefix(200))
                self.log("未识别到地址，OCR 原文（截前 200 字）：")
                self.log(preview.isEmpty ? "（没有读到任何文字）" : preview)
                self.finish(title: "识别失败",
                            detail: "尽量正对屏幕、让文字占满画面，或从相册选屏幕截图再识别",
                            kind: .failure)
                return
            }
            self.log("识别到 \(outcome.addresses.count) 条：")
            outcome.addresses.forEach { self.log("  " + $0) }
            self.connect(addresses: outcome.addresses)
        }
    }

    // MARK: - 工具

    func log(_ line: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            var text = self.logText
            text += line + "\n"
            if text.count > 12000 {
                text = String(text.suffix(10000))
            }
            self.logText = text
        }
    }

    func clearLog() {
        logText = ""
    }

    func status(title: String, detail: String, kind: StatusKind) {
        DispatchQueue.main.async { [weak self] in
            self?.statusTitle = title
            self?.statusDetail = detail
            self?.statusKind = kind
        }
    }
}

/// 枚举本机网卡名，用于给 fe80:: 补 scope
enum InterfaceScanner {
    static func names() -> [String] {
        var result: [String] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var withIPv4: [String] = []
        var others: [String] = []
        var node: UnsafeMutablePointer<ifaddrs>? = first
        while let current = node {
            defer { node = current.pointee.ifa_next }
            guard let address = current.pointee.ifa_addr else { continue }
            guard address.pointee.sa_family == UInt8(AF_INET)
                    || address.pointee.sa_family == UInt8(AF_INET6) else { continue }
            let name = String(cString: current.pointee.ifa_name)
            let flags = current.pointee.ifa_flags
            let isUp = (flags & UInt32(IFF_UP)) != 0
            let isLoopback = (flags & UInt32(IFF_LOOPBACK)) != 0
            guard isUp, !isLoopback else { continue }

            if address.pointee.sa_family == UInt8(AF_INET) {
                if !withIPv4.contains(name) { withIPv4.append(name) }
            } else if !others.contains(name) {
                others.append(name)
            }
        }
        result = withIPv4
        for name in others where !result.contains(name) {
            result.append(name)
        }
        return result
    }
}
