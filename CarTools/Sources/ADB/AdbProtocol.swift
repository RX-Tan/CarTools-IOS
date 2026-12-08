import Foundation

/// ADB 线协议常量与报文头。
/// 与安卓版逐字节一致：24 字节头，字段小端，末字段是命令字的按位取反。
enum AdbProtocol {
    static let aSync: UInt32 = 0x434e5953
    static let aCnxn: UInt32 = 0x4e584e43
    static let aOpen: UInt32 = 0x4e45504f
    static let aOkay: UInt32 = 0x59414b4f
    static let aClse: UInt32 = 0x45534c43
    static let aWrte: UInt32 = 0x45545257
    static let aAuth: UInt32 = 0x48545541

    static let authToken: UInt32 = 1
    static let authSignature: UInt32 = 2
    static let authRSAPublicKey: UInt32 = 3

    static let connectVersion: UInt32 = 0x01000000
    static let maxPayload = 256 * 1024
    static let headerSize = 24

    /// 拼一个完整报文：24 字节头 + 数据体
    static func pack(command: UInt32, arg0: UInt32, arg1: UInt32, payload: Data?) -> Data {
        let body = payload ?? Data()
        var out = Data(capacity: headerSize + body.count)
        out.append(contentsOf: uint32LE(command))
        out.append(contentsOf: uint32LE(arg0))
        out.append(contentsOf: uint32LE(arg1))
        out.append(contentsOf: uint32LE(UInt32(body.count)))
        out.append(contentsOf: uint32LE(body.isEmpty ? 0 : crc32(body)))
        out.append(contentsOf: uint32LE(command ^ 0xffffffff))
        out.append(body)
        return out
    }

    /// ADB 头里的校验字段用 CRC32（与 Java 的 java.util.zip.CRC32 一致）
    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xffffffff
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                if crc & 1 == 1 {
                    crc = (crc >> 1) ^ 0xedb88320
                } else {
                    crc >>= 1
                }
            }
        }
        return crc ^ 0xffffffff
    }

    static func uint32LE(_ value: UInt32) -> [UInt8] {
        [UInt8(value & 0xff),
         UInt8((value >> 8) & 0xff),
         UInt8((value >> 16) & 0xff),
         UInt8((value >> 24) & 0xff)]
    }

    static func readUInt32(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[data.startIndex + offset])
            | (UInt32(data[data.startIndex + offset + 1]) << 8)
            | (UInt32(data[data.startIndex + offset + 2]) << 16)
            | (UInt32(data[data.startIndex + offset + 3]) << 24)
    }
}
