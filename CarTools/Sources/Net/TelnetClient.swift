import Foundation
import Darwin

/// 走车机自带 telnet 调试口（默认 23）执行 shell 命令。
///
/// 与 adb 完全不同：没有握手、没有授权弹窗，连上就是一路直通 shell。
/// 结束判定沿用原软件的做法：命令后面追加一条 `echo <唯一标记>`，读到标记即结束。
final class TelnetClient: ShellChannel {

    static let defaultPort: UInt16 = 23

    var onLog: ((String) -> Void)?

    private var descriptor: Int32 = -1
    private(set) var isConnected = false

    var label: String { "Telnet" }

    // MARK: - 连接

    func connect(host: String, port: UInt16, timeoutMs: Int) throws {
        close()

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        hints.ai_flags = AI_NUMERICHOST

        var info: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, "\(port)", &hints, &info)
        guard status == 0, let first = info else {
            throw CTError("地址解析失败 \(host)：\(String(cString: gai_strerror(status)))")
        }
        defer { freeaddrinfo(info) }

        var lastError = "没有可用地址"
        var node: UnsafeMutablePointer<addrinfo>? = first
        while let current = node {
            let entry = current.pointee
            node = entry.ai_next
            let socketFD = Darwin.socket(entry.ai_family, entry.ai_socktype, entry.ai_protocol)
            if socketFD < 0 {
                lastError = "创建 socket 失败 errno \(errno)"
                continue
            }
            if connectWithTimeout(socketFD, entry, timeoutMs: timeoutMs) {
                descriptor = socketFD
                isConnected = true
                var tv = timeval(tv_sec: 0, tv_usec: 80_000)
                setsockopt(socketFD, SOL_SOCKET, SO_RCVTIMEO, &tv,
                           socklen_t(MemoryLayout<timeval>.size))
                var noDelay: Int32 = 1
                setsockopt(socketFD, IPPROTO_TCP, TCP_NODELAY, &noDelay,
                           socklen_t(MemoryLayout<Int32>.size))
                drain(quietMs: 350)
                log("Telnet 通道已连接 \(host):\(port)")
                return
            }
            lastError = "连接超时或被拒绝 \(host):\(port)"
            Darwin.close(socketFD)
        }
        throw CTError("Telnet 连接失败：\(lastError)")
    }

    private func connectWithTimeout(_ fd: Int32, _ entry: addrinfo, timeoutMs: Int) -> Bool {
        guard let address = entry.ai_addr else {
            return false
        }
        let original = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, original | O_NONBLOCK)
        let result = Darwin.connect(fd, address, entry.ai_addrlen)
        var ok = false
        if result == 0 {
            ok = true
        } else if errno == EINPROGRESS {
            var pollFD = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&pollFD, 1, Int32(timeoutMs))
            if ready > 0 {
                var error: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length)
                ok = error == 0
            }
        }
        _ = fcntl(fd, F_SETFL, original)
        return ok
    }

    // MARK: - 命令

    func exec(_ command: String, timeoutMs: Int) throws -> String {
        guard isConnected, descriptor >= 0 else {
            throw CTError("Telnet 通道未连接")
        }
        let token = "CT\(Int(Date().timeIntervalSince1970 * 1000))__"
        drain(quietMs: 60)

        let payload = command + "\n" + "echo " + token + "\n"
        try sendAll(payload)

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        let deadline = Date().addingTimeInterval(Double(max(timeoutMs, 500)) / 1000)

        while Date() < deadline {
            let read = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return recv(descriptor, base, raw.count, 0)
            }
            if read > 0 {
                buffer.append(contentsOf: chunk[0..<read])
                if let text = String(data: buffer, encoding: .utf8), text.contains(token) {
                    return clean(text, command: command, token: token)
                }
            } else if read == 0 {
                isConnected = false
                throw CTError("Telnet 连接被车机关闭")
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                continue
            } else {
                throw CTError("读取失败 errno \(errno)")
            }
        }

        let text = String(data: buffer, encoding: .utf8) ?? ""
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw CTError("Telnet 执行超时：\(command)")
        }
        return clean(text, command: command, token: token)
    }

    /// 手机里的 APK 推到车机：base64 分块 heredoc 追加 → 解码 → 回读大小
    func pushFile(_ fileURL: URL, remote: String, progress: ((Int64, Int64) -> Void)?) throws {
        let probe = try exec("command -v base64 || which base64 || echo NO_BASE64", timeoutMs: 8000)
        if probe.contains("NO_BASE64") {
            throw CTError("车机 shell 没有 base64 命令，无法用 Telnet 通道推送 APK")
        }
        let base64Path = remote + ".b64"
        _ = try exec("rm -f \(base64Path) \(remote)", timeoutMs: 8000)

        let data = try Data(contentsOf: fileURL)
        let total = Int64(data.count)
        var offset = 0
        let batchSize = 96 * 1024

        while offset < data.count {
            let end = min(offset + batchSize, data.count)
            let slice = data.subdata(in: offset..<end)
            let encoded = slice.base64EncodedString()

            var command = "cat >> \(base64Path) <<'CTEOF'\n"
            var index = encoded.startIndex
            while index < encoded.endIndex {
                let next = encoded.index(index, offsetBy: 76, limitedBy: encoded.endIndex)
                    ?? encoded.endIndex
                command += String(encoded[index..<next]) + "\n"
                index = next
            }
            command += "CTEOF\n"
            _ = try exec(command, timeoutMs: 90000)

            offset = end
            progress?(Int64(offset), total)
        }

        let result = try exec("base64 -d \(base64Path) > \(remote) && rm -f \(base64Path) && ls -l \(remote)",
                              timeoutMs: 90000)
        log("车机侧文件：" + result.trimmingCharacters(in: .whitespacesAndNewlines))
        if result.contains("No such file") || result.contains("not found") {
            throw CTError("解码失败：\(result)")
        }
    }

    func close() {
        isConnected = false
        if descriptor >= 0 {
            Darwin.close(descriptor)
            descriptor = -1
        }
    }

    // MARK: - 底层读写

    private func sendAll(_ text: String) throws {
        let bytes = Array(text.utf8)
        var sent = 0
        while sent < bytes.count {
            let written = bytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.send(descriptor, base.advanced(by: sent), bytes.count - sent, 0)
            }
            if written > 0 {
                sent += written
            } else if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                usleep(2000)
                continue
            } else {
                throw CTError("发送失败 errno \(errno)")
            }
        }
    }

    /// 读掉残留（横幅、提示符），最多等到静默。
    private func drain(quietMs: Int) {
        var chunk = [UInt8](repeating: 0, count: 4096)
        var deadline = Date().addingTimeInterval(Double(quietMs) / 1000)
        while Date() < deadline {
            let read = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return recv(descriptor, base, raw.count, 0)
            }
            if read > 0 {
                deadline = Date().addingTimeInterval(Double(quietMs) / 1000)
            } else if read == 0 {
                return
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                usleep(15_000)
            } else {
                return
            }
        }
    }

    /// 去掉结束标记、命令回显与多余回车。
    private func clean(_ raw: String, command: String, token: String) -> String {
        let echo = command.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines: [String] = []
        var firstContent = true
        for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            let noCR = line.replacingOccurrences(of: "\r", with: "")
            if noCR.contains(token) {
                continue
            }
            let trimmed = noCR.trimmingCharacters(in: .whitespaces)
            if firstContent && !trimmed.isEmpty {
                firstContent = false
                if trimmed == echo || trimmed.hasSuffix(echo) {
                    continue
                }
            }
            if !trimmed.isEmpty {
                firstContent = false
            }
            lines.append(noCR)
        }
        return lines.joined(separator: "\n")
    }

    private func log(_ message: String) {
        onLog?(message)
    }
}
