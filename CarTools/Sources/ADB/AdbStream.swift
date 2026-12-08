import Foundation

/// 一条 ADB 数据流，对应车机上某个服务的 stdin/stdout。
/// 读线程只负责入队，调用方按需取出，避免互相阻塞。
final class AdbStream {

    private let connection: AdbConnection
    private let condition = NSCondition()
    private var queue: [Data?] = []          // nil 代表流结束

    let localId: UInt32
    private(set) var remoteId: UInt32 = 0
    private var okay = false
    private var closed = false
    private var writable = true

    init(connection: AdbConnection, localId: UInt32) {
        self.connection = connection
        self.localId = localId
    }

    var isClosed: Bool {
        condition.lock()
        defer { condition.unlock() }
        return closed
    }

    /// 等待车机回 OKAY
    func awaitOkay(timeoutMs: Int) -> Bool {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        condition.lock()
        defer { condition.unlock() }
        while !okay && !closed {
            if !condition.wait(until: deadline) {
                return false
            }
        }
        return okay
    }

    func onOkay(remote: UInt32) {
        condition.lock()
        remoteId = remote
        okay = true
        writable = true
        condition.broadcast()
        condition.unlock()
    }

    func onWrite(_ payload: Data) {
        condition.lock()
        if !closed {
            queue.append(payload)
            condition.broadcast()
        }
        condition.unlock()
        connection.sendOkay(localId: localId, remoteId: remoteId)
    }

    func onClose() {
        condition.lock()
        closed = true
        queue.append(nil as Data?)
        condition.broadcast()
        condition.unlock()
        connection.removeStream(localId: localId)
    }

    /// 读一段输出；返回 nil 表示流已结束
    func read(timeoutMs: Int) throws -> Data? {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        condition.lock()
        defer { condition.unlock() }
        while queue.isEmpty && !closed {
            if !condition.wait(until: deadline) {
                throw AdbError.timeout("读取超时")
            }
        }
        guard !queue.isEmpty else {
            return nil
        }
        let item = queue.removeFirst()
        return item
    }

    func write(_ data: Data) throws {
        var offset = 0
        let total = data.count
        while offset < total {
            let size = min(AdbProtocol.maxPayload, total - offset)
            let chunk = data.subdata(in: (data.startIndex + offset)..<(data.startIndex + offset + size))
            offset += size
            try connection.sendWrite(localId: localId, remoteId: remoteId, payload: chunk)
        }
    }

    func close() {
        condition.lock()
        if closed {
            condition.unlock()
            return
        }
        closed = true
        queue.append(nil as Data?)
        condition.broadcast()
        condition.unlock()
        connection.sendClose(localId: localId, remoteId: remoteId)
        connection.removeStream(localId: localId)
    }
}

enum AdbError: Error, LocalizedError {
    case notConnected
    case timeout(String)
    case protocolError(String)
    case socket(String)

    var errorDescription: String? {
        switch self {
        case .notConnected: return "尚未连接车机"
        case .timeout(let message): return message
        case .protocolError(let message): return message
        case .socket(let message): return message
        }
    }
}
