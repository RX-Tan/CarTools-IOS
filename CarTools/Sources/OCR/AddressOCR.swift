import Foundation
import UIKit
import Vision

/// 车机屏幕上会同时显示多条 IPv6：fe80:: 的链路本地地址，
/// 加上两条 2408 开头的公网地址。这里全部读出来，交给上层逐条试。
enum AddressOCR {

    private static let pattern =
        "(?<![0-9a-zA-Z])[0-9a-fA-F]{0,4}(?::[0-9a-fA-F]{0,4}){2,7}"

    static func recognize(_ image: UIImage,
                          completion: @escaping (Result<[String], Error>) -> Void) {
        guard let cgImage = image.cgImage else {
            completion(.failure(OCRError.invalidImage))
            return
        }
        let request = VNRecognizeTextRequest { request, error in
            if let error = error {
                DispatchQueue.main.async { completion(.failure(error)) }
                return
            }
            let lines = (request.results as? [VNRecognizedTextObservation])?
                .compactMap { $0.topCandidates(1).first?.string }
                .joined(separator: "\n") ?? ""
            let addresses = extractAll(lines)
            DispatchQueue.main.async {
                if addresses.isEmpty {
                    completion(.failure(OCRError.nothingFound))
                } else {
                    completion(.success(addresses))
                }
            }
        }
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try handler.perform([request])
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    enum OCRError: LocalizedError {
        case invalidImage
        case nothingFound

        var errorDescription: String? {
            switch self {
            case .invalidImage: return "照片无法解析"
            case .nothingFound: return "没有识别到 IPv6 地址，请对准屏幕重新拍摄"
            }
        }
    }

    /// 取所有合法地址，链路本地排最前，去重，最多 4 条
    static func extractAll(_ raw: String) -> [String] {
        let text = normalize(raw)
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        var linkLocal: [String] = []
        var global: [String] = []
        var seen = Set<String>()

        regex.enumerateMatches(in: text, options: [], range: range) { match, _, _ in
            guard let match = match, let range = Range(match.range, in: text) else { return }
            let candidate = String(text[range])
            guard isValidIPv6(candidate) else { return }
            let lower = candidate.lowercased()
            guard !seen.contains(lower) else { return }
            seen.insert(lower)
            if lower.hasPrefix("fe80:") || lower.hasPrefix("fec0:") {
                linkLocal.append(lower)
            } else {
                global.append(lower)
            }
        }

        var result = linkLocal
        result.append(contentsOf: global)
        return Array(result.prefix(4))
    }

    /// 全角转半角、丢空白和方括号，纠正几个必然误识别的字符
    static func normalize(_ raw: String) -> String {
        var out = ""
        for scalar in raw.unicodeScalars {
            var value = scalar.value
            if value == 0xFF1A || value == 0xFE55 {      // 全角冒号
                out.append(":")
                continue
            }
            if value >= 0xFF10 && value <= 0xFF19 {      // 全角数字
                value = value - 0xFF10 + 0x30
            } else if value >= 0xFF41 && value <= 0xFF5A { // 全角小写
                value = value - 0xFF41 + 0x61
            } else if value >= 0xFF21 && value <= 0xFF3A { // 全角大写
                value = value - 0xFF21 + 0x41
            }
            guard let scalar = UnicodeScalar(value) else { continue }
            switch scalar {
            case " ", "\t", "\r", "\n", "[", "]":
                continue
            case "O", "o":
                out.append("0")
            case "l", "I":
                out.append("1")
            default:
                out.append(Character(scalar))
            }
        }
        return out
    }

    static func isValidIPv6(_ candidate: String) -> Bool {
        guard candidate.contains(":") else { return false }
        var address = in6_addr()
        return candidate.withCString { inet_pton(AF_INET6, $0, &address) } == 1
    }
}
