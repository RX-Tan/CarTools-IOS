import Foundation

/// ADB sync 子协议，用于把 APK 推到车机。
/// 报文是 8 字节头：4 字节 ASCII 指令 + 4 字节小端长度。
final class AdbSync {

    private let connection: AdbConnection
    private static let fileMode = 33188   // 0100644

    init(connection: AdbConnection) {
        self.connection = connection
    }

    func push(fileURL: URL, remotePath: String, progress: ((Int64, Int64) -> Void)?) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let total = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0

        let stream = try connection.open(service: "sync:", timeoutMs: 10000)
        defer { stream.close() }

        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        try sendRequest(stream, id: "SEND", length: remotePath.utf8.count)
        try stream.write(Data(remotePath.utf8))
        try stream.write(Data((String(AdbSync.fileMode) + "\u{0}").utf8))

        var sent: Int64 = 0
        while true {
            let chunk = handle.readData(ofLength: 64 * 1024)
            if chunk.isEmpty { break }
            try sendRequest(stream, id: "DATA", length: chunk.count)
            try stream.write(chunk)
            sent += Int64(chunk.count)
            progress?(sent, total)
        }

        // DONE 的长度字段带文件修改时间（秒）
        try sendRequest(stream, id: "DONE", length: Int(modified))

        let reply = try readReply(stream)
        guard reply == "OKAY" else {
            throw AdbError.protocolError("车机拒绝写入：\(reply)")
        }
        try sendRequest(stream, id: "QUIT", length: 0)
    }

    private func sendRequest(_ stream: AdbStream, id: String, length: Int) throws {
        var header = Data()
        header.append(contentsOf: Array(id.utf8))
        header.append(contentsOf: AdbProtocol.uint32LE(UInt32(length)))
        try stream.write(header)
    }

    private func readReply(_ stream: AdbStream) throws -> String {
        let header = try readFully(stream, 8)
        let id = String(data: header.prefix(4), encoding: .utf8) ?? "????"
        let length = Int(AdbProtocol.readUInt32(header, 4))
        if id == "FAIL" && length > 0 {
            let message = try readFully(stream, length)
            return "FAIL " + (String(data: message, encoding: .utf8) ?? "")
        }
        return id
    }

    private func readFully(_ stream: AdbStream, _ size: Int) throws -> Data {
        var out = Data()
        while out.count < size {
            guard let chunk = try stream.read(timeoutMs: 15000) else {
                throw AdbError.protocolError("sync 流提前结束")
            }
            out.append(chunk)
        }
        return out
    }
}
