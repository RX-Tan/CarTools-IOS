import CoreImage
import Foundation
import UIKit
import Vision

/// 车机屏幕上会同时显示多条 IPv6：fe80:: 的链路本地地址，
/// 加上两条 2408 开头的公网地址。这里全部读出来，交给上层逐条试。
enum AddressOCR {

    struct Outcome {
        let addresses: [String]
        let rawText: String
    }

    private static let context = CIContext(options: nil)

    static func recognize(_ image: UIImage,
                          completion: @escaping (Outcome) -> Void) {
        guard let cgImage = prepare(image) else {
            DispatchQueue.main.async {
                completion(Outcome(addresses: [], rawText: ""))
            }
            return
        }

        let request = VNRecognizeTextRequest { request, _ in
            let observations = request.results as? [VNRecognizedTextObservation] ?? []
            var lines: [String] = []
            for observation in observations {
                for candidate in observation.topCandidates(2) {
                    lines.append(candidate.string)
                }
            }
            let raw = lines.joined(separator: "\n")
            let addresses = extractAll(raw)
            DispatchQueue.main.async {
                completion(Outcome(addresses: addresses, rawText: raw))
            }
        }
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]
        request.minimumTextHeight = 0.01

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try handler.perform([request])
            } catch {
                DispatchQueue.main.async {
                    completion(Outcome(addresses: [], rawText: ""))
                }
            }
        }
    }

    /// 拍照的方向要先烘焙进像素，否则竖着拍的照片 Vision 会按横图去认，几乎认不出来。
    /// 再把画面拉到 2000 像素宽、去色、拉对比度、轻微锐化——车机屏幕偏灰、反光时这一步差别很大。
    private static func prepare(_ image: UIImage) -> CGImage? {
        var source = image
        if image.imageOrientation != .up {
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = 1
            let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
            source = renderer.image { _ in
                image.draw(in: CGRect(origin: .zero, size: image.size))
            }
        }
        guard let cgImage = source.cgImage ?? image.cgImage else { return nil }

        let input = CIImage(cgImage: cgImage)
        let width = input.extent.width
        guard width > 0 else { return cgImage }

        let scale = min(3.0, max(0.5, 2000 / width))
        let scaled = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let gray = scaled.applyingFilter("CIColorControls", parameters: [
            "inputSaturation": 0,
            "inputContrast": 1.55,
            "inputBrightness": 0.03
        ])
        let sharp = gray.applyingFilter("CIUnsharpMask", parameters: [
            "inputRadius": 2.0,
            "inputIntensity": 0.5
        ])
        let output = sharp.cropped(to: sharp.extent)
        return context.createCGImage(output, from: output.extent) ?? cgImage
    }

    /// 取所有合法地址，链路本地排最前，去重，最多 4 条
    static func extractAll(_ raw: String) -> [String] {
        var found: [String] = []
        var seen = Set<String>()

        let rawLines = raw.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
        for line in rawLines {
            let cleaned = normalize(String(line))
            let attempts = [cleaned, cleaned.replacingOccurrences(of: " ", with: "")]
            for text in attempts {
                for candidate in candidates(in: text) {
                    let lower = candidate.lowercased()
                    guard !seen.contains(lower) else { continue }
                    seen.insert(lower)
                    found.append(lower)
                }
            }
        }

        let linkLocal = found.filter { $0.hasPrefix("fe80:") || $0.hasPrefix("fec0:") }
        let others = found.filter { !($0.hasPrefix("fe80:") || $0.hasPrefix("fec0:")) }
        return Array((linkLocal + others).prefix(4))
    }

    /// 一行里所有可能是 IPv6 的连续片段
    private static func candidates(in text: String) -> [String] {
        var result: [String] = []
        guard let regex = try? NSRegularExpression(pattern: "[0-9a-fA-F:]{3,}", options: []) else {
            return result
        }
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        regex.enumerateMatches(in: text, options: [], range: full) { match, _, _ in
            guard let match = match else { return }
            let token = ns.substring(with: match.range)
            for variant in variants(of: token) {
                if isValidIPv6(variant) {
                    result.append(variant)
                    return
                }
            }
        }
        return result
    }

    /// 片段两头常粘着前后文（"IPv6:" 的 6、行尾的字符），两侧各裁 0~3 个字符试一遍
    private static func variants(of token: String) -> [String] {
        var list: [String] = []
        let chars = Array(token)
        for leftTrim in 0...3 {
            for rightTrim in 0...3 {
                let body = chars.count - leftTrim - rightTrim
                guard body >= 8 else { continue }
                let slice = String(chars[leftTrim..<(leftTrim + body)])
                if !list.contains(slice) {
                    list.append(slice)
                }
            }
        }
        return list
    }

    /// 全角转半角、去掉前缀词、纠正几个必然误识别的字符
    static func normalize(_ raw: String) -> String {
        var text = ""
        for scalar in raw.unicodeScalars {
            var value = scalar.value
            if value == 0xFF1A { value = 0x3A }            // 全角冒号
            else if value == 0xFF0E { value = 0x2E }      // 全角句号
            else if value == 0xFF1B { value = 0x3B }      // 全角分号
            else if value == 0x3000 { value = 0x20 }      // 全角空格
            else if value >= 0xFF10 && value <= 0xFF19 { value = value - 0xFF10 + 0x30 }
            else if value >= 0xFF41 && value <= 0xFF5A { value = value - 0xFF41 + 0x61 }
            else if value >= 0xFF21 && value <= 0xFF3A { value = value - 0xFF21 + 0x41 }
            if let scalar = UnicodeScalar(value) {
                text.append(Character(scalar))
            }
        }
        // 车机常见写法 "IPv6: 2408:..."，前缀会粘到地址上，先摘掉
        text = text.replacingOccurrences(of: "IPv6", with: " ", options: .caseInsensitive)
        text = text.replacingOccurrences(of: "IPv4", with: " ", options: .caseInsensitive)
        text = text.replacingOccurrences(of: "addr", with: " ", options: .caseInsensitive)
        text = text.replacingOccurrences(of: "地址", with: " ")
        text = text.replacingOccurrences(of: "本机", with: " ")
        text = text.replacingOccurrences(of: "网关", with: " ")

        var fixed = ""
        for character in text {
            switch character {
            case "O", "o":
                fixed.append("0")
            case "I", "l":
                fixed.append("1")
            case "S", "s":
                fixed.append("5")
            case "[", "]", "(", ")", "（", "）", "'", "\"":
                continue
            default:
                fixed.append(character)
            }
        }
        // 冒号丢得多半是被认成了分号或句点
        if fixed.filter({ $0 == ":" }).count < 2 {
            fixed = fixed.replacingOccurrences(of: ";", with: ":")
            fixed = fixed.replacingOccurrences(of: ".", with: ":")
        }
        return fixed
    }

    static func isValidIPv6(_ candidate: String) -> Bool {
        guard candidate.contains(":") else { return false }
        var address = in6_addr()
        return candidate.withCString { inet_pton(AF_INET6, $0, &address) } == 1
    }
}
