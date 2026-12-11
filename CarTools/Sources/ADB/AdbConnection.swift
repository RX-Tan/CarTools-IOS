import Foundation

/// 直连车机 adbd 的 ADB 客户端，不依赖 adb server。
/// 握手 → RSA 认证 → 复用同一条连接打开多个 shell 流。
final class AdbConnection: ShellChannel {

    var onLog: ((String) -> Void)?
    var onAuthRequired: (() -> Void)?

    var label: String { "ADB" }

    private var fd: Int32 = -1
    private let sendLock = NSLock()
    private let streamLock = NSLock()
    private var streams: [UInt32: AdbStream] = [:]
    private var nextLocalId: UInt32 = 1

    private var crypto: AdbCrypto?
    private var readerThread: Thread?
    private let connectedFlag = AtomicFlag()

    // MARK: - 连接

    var isConnected: Bool {
        connectedFlag.value && fd >= 0
    }

    func connect(host: String, port: UInt16, crypto: AdbCrypto, timeoutMs: Int) throws {
        self.crypto = crypto

        let newFd = try openSocket(host: host, port: port, timeoutMs: timeoutMs)
        fd = newFd
        log("已建立 TCP 连接 \(host):\(port)")

        try send(command: AdbProtocol.aCnxn,
                 arg0: AdbProtocol.connectVersion,
                 arg1: UInt32(AdbProtocol.maxPayload),
                 payload: Data("host::features=shell_v2,cmd\u{0}".utf8))

        try handshake(timeoutMs: timeoutMs)

        // 握手完成后取消读超时
        var none = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &none,
                   socklen_t(MemoryLayout<timeval>.size))

        startReader()
    }

    private func openSocket(host: String, port: UInt16, timeoutMs: Int) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0, let head = result else {
            throw AdbError.socket("地址无法解析：\(host)")
        }
        defer { freeaddrinfo(result) }

        var lastError = "连接失败"
        var node: UnsafeMutablePointer<addrinfo>? = head
        while let current = node {
            let info = current.pointee
            let socketFd = socket(info.ai_family, info.ai_socktype, info.ai_protocol)
            if socketFd >= 0 {
                // 阻塞 connect 放到后台线程，主流程按超时放弃，避免卡几十秒
                let semaphore = DispatchSemaphore(value: 0)
                var code: Int32 = -1
                DispatchQueue.global(qos: .userInitiated).async {
                    code = Darwin.connect(socketFd, info.ai_addr, info.ai_addrlen)
                    semaphore.signal()
                }
                let waited = semaphore.wait(timeout: .now() + .milliseconds(timeoutMs))
                if waited == .success && code == 0 {
                    var one: Int32 = 1
                    setsockopt(socketFd, IPPROTO_TCP, TCP_NODELAY, &one,
                               socklen_t(MemoryLayout<Int32>.size))
                    var tv = timeval(tv_sec: timeoutMs / 1000,
                                     tv_usec: Int32((timeoutMs % 1000) * 1000))
                    setsockopt(socketFd, SOL_SOCKET, SO_RCVTIMEO, &tv,
                               socklen_t(MemoryLayout<timeval>.size))
                    return socketFd
                }
                Darwin.close(socketFd)
                lastError = waited == .timedOut ? "连接超时" : "连接被拒绝"
            }
            node = info.ai_next
        }
        throw AdbError.socket(lastError)
    }

    private func handshake(timeoutMs: Int) throws {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        var signatureSent = false

        while Date() < deadline {
            let header = try readExactly(AdbProtocol.headerSize)
            let command = AdbProtocol.readUInt32(header, 0)
            let arg0 = AdbProtocol.readUInt32(header, 4)
            let length = Int(AdbProtocol.readUInt32(header, 12))
            let payload = length > 0 ? try readExactly(length) : Data()

            if command == AdbProtocol.aCnxn {
                connectedFlag.value = true
                log("ADB 握手完成")
                return
            }

            if command == AdbProtocol.aAuth && arg0 == AdbProtocol.authToken {
                if !signatureSent {
                    guard let crypto = crypto, let signature = crypto.sign(payload) else {
                        throw AdbError.protocolError("RSA 签名失败")
                    }
                    try send(command: AdbProtocol.aAuth,
                             arg0: AdbProtocol.authSignature,
                             arg1: 0,
                             payload: signature)
                    signatureSent = true
                    log("已提交 RSA 签名")
                } else {
                    // 签名不被认可，改推公钥，车机屏幕上会弹授权框
                    guard let crypto = crypto else {
                        throw AdbError.protocolError("缺少密钥")
                    }
                    let publicKey = crypto.publicKeyString() + "\u{0}"
                    try send(command: AdbProtocol.aAuth,
                             arg0: AdbProtocol.authRSAPublicKey,
                             arg1: 0,
                             payload: Data(publicKey.utf8))
                    log("已推送公钥，等待车机确认授权")
                    onAuthRequired?()
                }
            }
        }
        throw AdbError.timeout("ADB 认证超时，车机可能未开启调试或未授权")
    }

    // MARK: - 读线程

    private func startReader() {
        let thread = Thread { [weak self] in
            self?.readLoop()
        }
        thread.name = "adb-reader"
        thread.start()
        readerThread = thread
    }

    private func readLoop() {
        while fd >= 0 {
            do {
                let header = try readExactly(AdbProtocol.headerSize)
                let command = AdbProtocol.readUInt32(header, 0)
                let arg0 = AdbProtocol.readUInt32(header, 4)
                let arg1 = AdbProtocol.readUInt32(header, 8)
                let length = Int(AdbProtocol.readUInt32(header, 12))
                let payload = length > 0 ? try readExactly(length) : Data()

                let stream = streamFor(arg0)
                if command == AdbProtocol.aOkay {
                    stream?.onOkay(remote: arg1)
                } else if command == AdbProtocol.aWrte && payload.count > 0 {
                    stream?.onWrite(payload)
                } else if command == AdbProtocol.aClse {
                    stream?.onClose()
                }
            } catch {
                if connectedFlag.value {
                    log("连接中断：\(error.localizedDescription)")
                }
                break
            }
        }
        connectedFlag.value = false
        closeSocket()
    }

    // MARK: - 流

    func open(service: String, timeoutMs: Int) throws -> AdbStream {
        guard isConnected else {
            throw AdbError.notConnected
        }
        let localId = nextLocalId
        nextLocalId += 1
        let stream = AdbStream(connection: self, localId: localId)
        streamLock.lock()
        streams[localId] = stream
        streamLock.unlock()

        try send(command: AdbProtocol.aOpen, arg0: localId, arg1: 0,
                 payload: Data((service + "\u{0}").utf8))

        if !stream.awaitOkay(timeoutMs: timeoutMs) {
            removeStream(localId: localId)
            throw AdbError.timeout("打开服务超时：\(service)")
        }
        return stream
    }

    /// 执行一条 shell 命令，返回全部输出
    func exec(_ command: String, timeoutMs: Int) throws -> String {
        let stream = try open(service: "shell:" + command, timeoutMs: timeoutMs)
        var output = Data()
        defer { stream.close() }
        while let chunk = try stream.read(timeoutMs: timeoutMs) {
            output.append(chunk)
        }
        return String(data: output, encoding: .utf8) ?? ""
    }

    func sendOkay(localId: UInt32, remoteId: UInt32) {
        _ = try? send(command: AdbProtocol.aOkay, arg0: localId, arg1: remoteId, payload: nil)
    }

    func sendWrite(localId: UInt32, remoteId: UInt32, payload: Data) throws {
        try send(command: AdbProtocol.aWrte, arg0: localId, arg1: remoteId, payload: payload)
    }

    func sendClose(localId: UInt32, remoteId: UInt32) {
        _ = try? send(command: AdbProtocol.aClse, arg0: localId, arg1: remoteId, payload: nil)
    }

    func removeStream(localId: UInt32) {
        streamLock.lock()
        streams.removeValue(forKey: localId)
        streamLock.unlock()
    }

    private func streamFor(_ localId: UInt32) -> AdbStream? {
        streamLock.lock()
        defer { streamLock.unlock() }
        return streams[localId]
    }

    // MARK: - 收发

    private func send(command: UInt32, arg0: UInt32, arg1: UInt32, payload: Data?) throws {
        let packet = AdbProtocol.pack(command: command, arg0: arg0, arg1: arg1, payload: payload)
        sendLock.lock()
        defer { sendLock.unlock() }
        guard fd >= 0 else { throw AdbError.notConnected }
        try writeAll(packet)
    }

    private func writeAll(_ data: Data) throws {
        var offset = 0
        let total = data.count
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            while offset < total {
                let written = Darwin.send(fd, base + offset, total - offset, 0)
                if written <= 0 {
                    throw AdbError.socket("发送失败 errno=\(errno)")
                }
                offset += written
            }
        }
    }

    private func readExactly(_ count: Int) throws -> Data {
        var data = Data(count: count)
        let ok = data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < count {
                let read = Darwin.recv(fd, base + offset, count - offset, 0)
                if read <= 0 {
                    return false
                }
                offset += read
            }
            return true
        }
        guard ok else {
            throw AdbError.socket("连接被对端关闭")
        }
        return data
    }

    private func log(_ message: String) {
        onLog?(message)
    }

    func close() {
        connectedFlag.value = false
        closeSocket()
        streamLock.lock()
        let all = Array(streams.values)
        streams.removeAll()
        streamLock.unlock()
        for stream in all {
            stream.onClose()
        }
    }

    private func closeSocket() {
        guard fd >= 0 else { return }
        Darwin.close(fd)
        fd = -1
    }
}

/// 简单的线程安全布尔
final class AtomicFlag {
    private let lock = NSLock()
    private var storage = false

    var value: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            storage = newValue
            lock.unlock()
        }
    }
}
