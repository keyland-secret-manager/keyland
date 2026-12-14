import XCTest

/// github 插件的脚本行为：health 拿 token 问 GitHub 判过期、install 给申请步骤。
/// 直接跑脚本（curl 用 stub）—— 插件运行器那一层 PluginTests 已覆盖。
final class GitHubPluginTests: XCTestCase {
    private var dirs: [URL] = []
    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
    }

    private func tmpDir() -> URL {
        let d = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kl-ghplugin-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        dirs.append(d)
        return d
    }

    private var pluginDir: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("marketplace/plugins/github")
    }

    /// 跑插件里的一个脚本。`curlOutput` 给了就先放一个 stub curl 在 PATH 前面（脚本只看响应头）。
    private func run(_ script: String, curlOutput: String? = nil, value: String = "tok") throws -> String {
        guard FileManager.default.fileExists(atPath: pluginDir.appendingPathComponent(script).path) else {
            throw XCTSkip("找不到插件脚本：\(pluginDir.path)/\(script)")
        }
        let dir = tmpDir()
        var path = "/usr/bin:/bin:/usr/sbin:/sbin"
        if let curlOutput {
            let stub = dir.appendingPathComponent("curl")
            try ("#!/bin/sh\ncat <<'EOF'\n" + curlOutput + "\nEOF\n")
                .write(to: stub, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
            path = dir.path + ":" + path
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [pluginDir.appendingPathComponent(script).path]
        p.environment = ["PATH": path, "HOME": NSHomeDirectory()]
        let stdin = Pipe(), stdout = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = Pipe()
        try p.run()
        stdin.fileHandleForWriting.write(Data("{\"value\":\"\(value)\"}".utf8))
        try? stdin.fileHandleForWriting.close()
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func iso(_ secondsFromNow: Int) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return f.string(from: Date().addingTimeInterval(TimeInterval(secondsFromNow)))
    }

    /// 过期档位：30 天 ok、5 天 warn、2 天 error（阈值 14/3）。
    func testHealthReadsExpiryAndScales() throws {
        let far = try run("health.sh", curlOutput:
            "HTTP/1.1 200 OK\r\ngithub-authentication-token-expiration: \(iso(30 * 86400))\r\n")
        XCTAssertTrue(far.contains("\"state\":\"ok\"") && far.contains("天过期"), far)
        let near = try run("health.sh", curlOutput:
            "HTTP/1.1 200 OK\r\ngithub-authentication-token-expiration: \(iso(5 * 86400))\r\n")
        XCTAssertTrue(near.contains("\"state\":\"warn\""), near)
        let urgent = try run("health.sh", curlOutput:
            "HTTP/1.1 200 OK\r\ngithub-authentication-token-expiration: \(iso(2 * 86400))\r\n")
        XCTAssertTrue(urgent.contains("\"state\":\"error\""), urgent)
    }

    /// 坏情形：401 直接 error；classic 没头 → ok + 如实说读不到；"≈当前时间"怪头 → warn 不报过期。
    func testHealthHandlesBadAndMissingExpiry() throws {
        let unauthorized = try run("health.sh", curlOutput: "HTTP/1.1 401 Unauthorized\r\n\r\n")
        XCTAssertTrue(unauthorized.contains("\"state\":\"error\"") && unauthorized.contains("无效"), unauthorized)
        let noHeader = try run("health.sh", curlOutput: "HTTP/1.1 200 OK\r\nX-OAuth-Scopes: repo\r\n")
        XCTAssertTrue(noHeader.contains("\"state\":\"ok\"") && noHeader.contains("读不到"), noHeader)
        let suspicious = try run("health.sh", curlOutput:
            "HTTP/1.1 200 OK\r\ngithub-authentication-token-expiration: \(iso(0))\r\n")
        XCTAssertTrue(suspicious.contains("\"state\":\"warn\"") && suspicious.contains("可疑"), suspicious)
    }

    /// 没给明文（needs_value 没过）→ warn 说清楚怎么手跑，不装作查过。
    func testHealthWithoutValueSaysSo() throws {
        let out = try run("health.sh", curlOutput: "HTTP/1.1 200 OK\r\n", value: "")
        XCTAssertTrue(out.contains("\"state\":\"warn\"") && out.contains("with-value"), out)
    }

    /// install 的步骤：两种申请页都要能点开 + 贴回来那一步。
    func testInstallStepsOpenTokenPagesAndAskPaste() throws {
        let out = try run("install.sh")
        XCTAssertTrue(out.contains("github.com/settings/personal-access-tokens"), out)
        XCTAssertTrue(out.contains("github.com/settings/tokens"), out)
        XCTAssertTrue(out.contains("\"kind\":\"input\""), out)
    }
}
