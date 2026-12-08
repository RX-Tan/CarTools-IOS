import Foundation
import Security

/// ADB 认证的 RSA 密钥。
///
/// 车机 adbd 只认 adb 自定义的 524 字节公钥结构（小端），
/// 所以拿到系统里的 RSA 密钥后必须自己按 RSAPublicKey 拼一遍。
final class AdbCrypto {

    private let privateKey: SecKey
    private let modulusBytes: [UInt8]     // 大端，256 字节
    private let exponent: UInt32

    static let keyBits = 2048
    static let modulusBytesCount = 256
    static let publicKeyEncodedSize = 524

    private init(privateKey: SecKey, modulus: [UInt8], exponent: UInt32) {
        self.privateKey = privateKey
        self.modulusBytes = modulus
        self.exponent = exponent
    }

    // MARK: - 生成与持久化

    static func loadOrCreate(directory: URL) -> AdbCrypto? {
        let file = directory.appendingPathComponent("adbkey")
        if let data = try? Data(contentsOf: file), let crypto = make(fromPKCS1: data) {
            return crypto
        }
        guard let crypto = generate() else { return nil }
        if let cfData = SecKeyCopyExternalRepresentation(crypto.privateKey, nil) {
            let der = cfData as Data
            try? der.write(to: file, options: [.atomic])
        }
        return crypto
    }

    private static func generate() -> AdbCrypto? {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits: keyBits,
            kSecAttrIsPermanent: false
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            return nil
        }
        guard let cfData = SecKeyCopyExternalRepresentation(key, &error) else {
            return nil
        }
        return make(fromPKCS1: cfData as Data)
    }

    private static func make(fromPKCS1 der: Data) -> AdbCrypto? {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits: keyBits
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, &error) else {
            return nil
        }
        guard let parsed = parsePrivateKey(der) else { return nil }
        return AdbCrypto(privateKey: key, modulus: parsed.modulus, exponent: parsed.exponent)
    }

    // MARK: - 签名与公钥

    /// 对 adbd 下发的 TOKEN 做 SHA1withRSA
    func sign(_ token: Data) -> Data? {
        var error: Unmanaged<CFError>?
        let signature = SecKeyCreateSignature(privateKey,
                                              .rsaSignatureMessagePKCS1v15SHA1,
                                              token as CFData,
                                              &error)
        guard let data = signature else { return nil }
        return data as Data
    }

    /// 车机首次连接时下发的公钥串（调用方补 \0）
    func publicKeyString() -> String {
        let payload = encodeAndroidPublicKey()
        return payload.base64EncodedString() + " car@cartools"
    }

    private func encodeAndroidPublicKey() -> Data {
        let modulus = BigUInt(bigEndian: modulusBytes)
        let n = modulus.littleEndianBytes(AdbCrypto.modulusBytesCount)
        let rrValue = modulus.rr()
        let rr = rrValue.littleEndianBytes(AdbCrypto.modulusBytesCount)

        // -1/n mod 2^32
        let inverse = modulus.inverseMod32
        let n0inv = (0 &- inverse)

        var out = Data(capacity: AdbCrypto.publicKeyEncodedSize)
        out.append(contentsOf: AdbProtocol.uint32LE(UInt32(AdbCrypto.modulusBytesCount / 4)))
        out.append(contentsOf: AdbProtocol.uint32LE(n0inv))
        out.append(contentsOf: n)
        out.append(contentsOf: rr)
        out.append(contentsOf: AdbProtocol.uint32LE(exponent))
        return out
    }

    // MARK: - PKCS#1 私钥解析

    /// RSAPrivateKey ::= SEQUENCE { version, modulus, publicExponent, ... }
    /// 只取前三个 INTEGER，其余不关心。
    private static func parsePrivateKey(_ der: Data) -> (modulus: [UInt8], exponent: UInt32)? {
        var offset = 0
        let bytes = [UInt8](der)

        func readLength() -> Int? {
            guard offset < bytes.count else { return nil }
            var length = Int(bytes[offset])
            offset += 1
            if length & 0x80 != 0 {
                let count = length & 0x7f
                guard count > 0, count <= 4, offset + count <= bytes.count else { return nil }
                length = 0
                for _ in 0..<count {
                    length = (length << 8) | Int(bytes[offset])
                    offset += 1
                }
            }
            return length
        }

        func readInteger() -> [UInt8]? {
            guard offset < bytes.count, bytes[offset] == 0x02 else { return nil }
            offset += 1
            guard let length = readLength(), offset + length <= bytes.count else { return nil }
            var value = Array(bytes[offset..<(offset + length)])
            offset += length
            // DER 正数前导 0x00
            while value.count > 1 && value[0] == 0 {
                value.removeFirst()
            }
            return value
        }

        guard offset < bytes.count, bytes[offset] == 0x30 else { return nil }
        offset += 1
        _ = readLength()                     // 整个 SEQUENCE 的长度，用不上
        _ = readInteger()                    // version
        guard let modulus = readInteger() else { return nil }
        guard let exponentBytes = readInteger() else { return nil }
        var exponent: UInt32 = 0
        for byte in exponentBytes {
            exponent = (exponent << 8) | UInt32(byte)
        }
        guard modulus.count <= modulusBytesCount else { return nil }
        // 补齐到 256 字节
        var padded = [UInt8](repeating: 0, count: modulusBytesCount - modulus.count)
        padded.append(contentsOf: modulus)
        return (padded, exponent)
    }
}
