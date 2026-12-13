import Foundation
import Security

/// 统一错误类型：`description` 直接进用户终端，别写内部黑话。
public struct KeylandError: Error, CustomStringConvertible, LocalizedError {
    public let message: String

    public init(_ message: String) { self.message = message }
    public var description: String { message }
    public var errorDescription: String? { message }
}

/// 环境（dev/staging/prod…）。缺省名沿用 Infisical CLI 的默认 `dev`，兼容层就不需要做名字映射。
public enum Environment {
    public static let `default` = "dev"

    public static func valid(_ s: String) -> Bool {
        s.range(of: "^[a-z0-9][a-z0-9_-]{0,31}$", options: .regularExpression) != nil
    }
}

public enum Util {
    /// 系统 CSPRNG。CryptoKit 的 `SymmetricKey(size:)` 也走它，这里给非 Key 场景用。
    public static func randomBytes(_ n: Int) -> Data {
        var out = [UInt8](repeating: 0, count: n)
        let st = SecRandomCopyBytes(kSecRandomDefault, n, &out)
        precondition(st == errSecSuccess, "SecRandomCopyBytes failed: \(st)")
        return Data(out)
    }

    /// 尽力清零。Swift `Data` 的临时拷贝不受控，这是尽力而非保证（DESIGN.md §5）。
    public static func wipe(_ data: inout Data) {
        data.withUnsafeMutableBytes { raw in
            if let p = raw.baseAddress { memset(p, 0, raw.count) }
        }
    }

    public static func wipe(_ bytes: inout [UInt8]) {
        bytes.withUnsafeMutableBufferPointer { p in
            if let b = p.baseAddress { memset(b, 0, p.count) }
        }
    }

    public static func now() -> Int { Int(Date().timeIntervalSince1970) }

    /// `YYYY-MM-DD` → unix 秒，按**本机时区**的零点。
    /// 按 UTC 解析的话，东八区写 `--expires 2027-03-01` 会在 `ls` 里显示成
    /// `2027-03-01 08:00:00`，看着像差了一天 —— 用户写日期想的是自己那儿的零点。
    /// CLI 与 MCP 共用这一处，两边对同一个日期的理解必须一致。
    public static func parseLocalDate(_ text: String) -> Int? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyy-MM-dd"
        guard let d = f.date(from: text) else { return nil }
        return Int(d.timeIntervalSince1970)
    }

    /// 本机时区的 `yyyy-MM-dd HH:mm:ss`。审计、`ls`、MCP 的输出都用它：同一台机器上
    /// "什么时候"只该有一种写法（`locale` 相关的格式让单测钉不住）。
    public static func stamp(_ ts: Int) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
    }

    /// 终端里读一行口令：关掉回显，别把口令打进日志/录屏。
    /// 不是 tty 就返回 nil —— 调用方改走 `--stdin` / `--passphrase-from-file`（launchd 起的
    /// 进程没有 tty，这也是 CLI 只在用户终端里做交互的原因）。
    public static func readSecret(prompt: String) -> String? {
        let fd = FileHandle.standardInput.fileDescriptor
        guard isatty(fd) == 1 else { return nil }
        var saved = termios()
        guard tcgetattr(fd, &saved) == 0 else { return nil }
        FileHandle.standardError.write(Data((prompt + " ").utf8))
        var raw = saved
        raw.c_lflag &= ~UInt(ECHO)
        guard tcsetattr(fd, TCSAFLUSH, &raw) == 0 else { return nil }
        defer {
            tcsetattr(fd, TCSAFLUSH, &saved)
            FileHandle.standardError.write(Data("\n".utf8))
        }
        // 一字节一读：echo 关了，退格得自己处理（否则打错只能重来）
        var bytes: [UInt8] = []
        var byte: [UInt8] = [0]
        while read(fd, &byte, 1) == 1 {
            switch byte[0] {
            case 0x0a: return String(decoding: bytes, as: UTF8.self)
            case 0x0d: continue
            case 0x7f, 0x08: if !bytes.isEmpty { bytes.removeLast() }
            default: bytes.append(byte[0])
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

extension Data {
    func hexPrefix(_ n: Int = 12) -> String {
        map { String(format: "%02x", $0) }.prefix(n).joined()
    }
}

/// 给 `X-Api-Key` 用的凭据编码：URL-safe、去 padding、**保留 `+`**（base64URL 的 `+` 不是空格，
/// 而 Infisical 服务端要求令牌不含 `=`，两边都得守）。
public enum Token {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// 定长比较，别用 `==`：bearer 走的是网络，短路的字符串比较会把"对到第几位"漏进时间差里。
public enum ConstTime {
    public static func equals(_ a: String, _ b: String) -> Bool {
        equals(Array(a.utf8), Array(b.utf8))
    }

    public static func equals(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        // 长度不等也要走完较短的那圈，别再引入额外的早退
        var diff: UInt8 = UInt8(truncatingIfNeeded: a.count ^ b.count)
        for i in 0..<min(a.count, b.count) { diff |= a[i] ^ b[i] }
        return diff == 0
    }
}
