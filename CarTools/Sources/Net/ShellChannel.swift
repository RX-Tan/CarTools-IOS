import Foundation

/// 车机命令通道：telnet 调试口与 adb 都实现这一套，界面层不必区分。
protocol ShellChannel: AnyObject {
    var isConnected: Bool { get }
    var label: String { get }
    func exec(_ command: String, timeoutMs: Int) throws -> String
    func close()
}

/// 统一的错误类型，便于把中文提示直接给界面。
struct CTError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? {
        message
    }
}
