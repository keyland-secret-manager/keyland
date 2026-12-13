import XCTest
@testable import KeylandCore

/// 公钥的出口（`keyland install ssh --target` 的远端脚本、`export ssh` 的 .pub）。
/// 钉的是两件会真出事的：comment 里的引号不能变成远端命令注入；装过不能再装一遍。
final class SSHInstallTests: XCTestCase {
    private func ed25519Blob() throws -> Data {
        // 32 字节公钥打成 openssh 的 blob（string "ssh-ed25519" + string key）
        var raw = Data()
        func str(_ s: String) {
            var len = UInt32(s.utf8.count).bigEndian
            raw.append(Data(bytes: &len, count: 4))
            raw.append(contentsOf: s.utf8)
        }
        str("ssh-ed25519")
        str(String(repeating: "k", count: 43))   // 内容无所谓，长度像 base64 就行
        return raw
    }

    func testPublicKeyLineRoundTrips() throws {
        let blob = try ed25519Blob()
        let line = try XCTUnwrap(SSHKey.publicKeyLine(blob: blob, comment: "me@mbp"))
        XCTAssertTrue(line.hasPrefix("ssh-ed25519 "), line)
        XCTAssertTrue(line.hasSuffix(" me@mbp"), line)
        XCTAssertEqual(SSHKey.blob(fromPublicKeyLine: line), blob, "公钥行要能原样解回去")
    }

    func testShellQuoteEscapesSingleQuotes() {
        // comment 里一个单引号就能把远端命令截断 —— 这是注入，不是格式问题
        let q = SSHInstall.shellQuote("abc'def")
        XCTAssertEqual(q, "'abc'\\''def'")
        let script = SSHInstall.remoteScript(pubLine: "ssh-ed25519 AAAA evil'; touch /tmp/pwn; echo '")
        XCTAssertTrue(script.contains("'ssh-ed25519 AAAA evil'\\''; touch /tmp/pwn; echo '\\'''"), script)
        XCTAssertFalse(script.contains("evil'; touch"), "单引号没被拆开，后面就是可执行的注入：\(script)")
    }

    func testRemoteScriptIsIdempotent() throws {
        // 真跑一遍 sh：装两次，第二次必须是 already，authorized_keys 里只有一行
        let home = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keyland-install-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let line = "ssh-ed25519 AAAATEST me@mbp"
        let script = SSHInstall.remoteScript(pubLine: line)
        func run() -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", script]
            p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
            let pipe = Pipe()
            p.standardOutput = pipe
            try? p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        XCTAssertEqual(run(), "added")
        XCTAssertEqual(run(), "already", "装过就该说 already，不能重复写")
        let keys = try String(contentsOfFile: home.appendingPathComponent(".ssh/authorized_keys").path,
                              encoding: .utf8)
        XCTAssertEqual(keys.components(separatedBy: "\n").filter { !$0.isEmpty }, [line],
                       "authorized_keys 里就该只有一行")
    }
}
