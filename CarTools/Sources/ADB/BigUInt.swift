import Foundation

/// 定长大整数，只做 adb 公钥编码需要的那几件事：
/// 双倍取模、比较、减法。RSA 模数固定 2048 位，所以不需要通用大数库。
struct BigUInt: Comparable {
    /// 小端 32 位字，留出额外高位防溢出
    private(set) var words: [UInt32]

    static let wordCount = 66   // 2112 位，足够容纳 2n

    init(words: [UInt32]) {
        var w = words
        if w.count < BigUInt.wordCount {
            w.append(contentsOf: [UInt32](repeating: 0, count: BigUInt.wordCount - w.count))
        }
        self.words = w
    }

    init(small: UInt32) {
        var w = [UInt32](repeating: 0, count: BigUInt.wordCount)
        w[0] = small
        self.words = w
    }

    /// 大端字节串（模数、指数的 DER 原始形式）
    init(bigEndian bytes: [UInt8]) {
        var w = [UInt32](repeating: 0, count: BigUInt.wordCount)
        let count = min(bytes.count, BigUInt.wordCount * 4)
        for i in 0..<count {
            let byte = bytes[bytes.count - 1 - i]
            let index = i / 4
            let shift = UInt32((i % 4) * 8)
            w[index] |= UInt32(byte) << shift
        }
        self.words = w
    }

    var isZero: Bool {
        words.allSatisfy { $0 == 0 }
    }

    static func < (lhs: BigUInt, rhs: BigUInt) -> Bool {
        var i = wordCount - 1
        while i >= 0 {
            if lhs.words[i] != rhs.words[i] {
                return lhs.words[i] < rhs.words[i]
            }
            i -= 1
        }
        return false
    }

    static func == (lhs: BigUInt, rhs: BigUInt) -> Bool {
        lhs.words == rhs.words
    }

    /// 左移一位。返回值可能达到 2n，调用方负责取模。
    func doubled() -> BigUInt {
        var w = [UInt32](repeating: 0, count: BigUInt.wordCount)
        var carry: UInt32 = 0
        for i in 0..<BigUInt.wordCount {
            let value = words[i]
            let high = value >> 31
            w[i] = (value << 1) | carry
            carry = high
        }
        return BigUInt(words: w)
    }

    /// 假定 self >= other
    func subtracting(_ other: BigUInt) -> BigUInt {
        var w = [UInt32](repeating: 0, count: BigUInt.wordCount)
        var borrow: UInt32 = 0
        for i in 0..<BigUInt.wordCount {
            let a = words[i]
            let b = other.words[i]
            let (diff1, over1) = a.subtractingReportingOverflow(b)
            let (diff2, over2) = diff1.subtractingReportingOverflow(borrow)
            w[i] = diff2
            borrow = (over1 || over2) ? 1 : 0
        }
        return BigUInt(words: w)
    }

    /// 取低 32 位
    var low32: UInt32 {
        words[0]
    }

    /// 模 2^32 的乘法逆（要求奇数），牛顿迭代 5 轮足够覆盖全部 32 位
    var inverseMod32: UInt32 {
        var x: UInt32 = 1
        for _ in 0..<5 {
            x = x &* (2 &- (low32 &* x))
        }
        return x
    }

    /// (2^4096) mod n —— adbd 做 Montgomery 乘时要用的 rr
    func rr() -> BigUInt {
        var r = BigUInt(small: 1)
        for _ in 0..<4096 {
            r = r.doubled()
            if !(r < self) {
                r = r.subtracting(self)
            }
        }
        return r
    }

    /// 按小端取指定字节宽度
    func littleEndianBytes(_ count: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            let index = i / 4
            let shift = UInt32((i % 4) * 8)
            if index < words.count {
                out[i] = UInt8((words[index] >> shift) & 0xff)
            }
        }
        return out
    }
}
