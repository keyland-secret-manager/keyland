import XCTest
@testable import KeylandCore

/// `agent.log` 的轮转。launchd 只会一直往那个文件里追加，没人轮转就跑不了 `agent status`
/// 指给人看的那份日志了，所以这块要有钉子。
///
/// 这里不调 `AgentLog.start`：那个会 `dup2` 掉测试进程的 stdout/stderr，剩下的测试就打在别的文件里了。
/// 没接管时轮转只做"改名 + 建新文件"，正是要钉的两件事；接管后的 `dup2` 靠端到端跑（见 docs/mcp.md 旁边那篇）。
final class AgentLogTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kl-log-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func logURL(_ name: String = "agent.log") -> URL { dir.appendingPathComponent(name) }

    @discardableResult
    private func write(_ bytes: Int, to url: URL, filler: String = "x") throws -> String {
        let text = String(repeating: filler, count: bytes)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return text
    }

    func testShouldRotateBoundary() {
        XCTAssertFalse(AgentLog.shouldRotate(size: nil), "量不到大小不该乱轮转")
        XCTAssertFalse(AgentLog.shouldRotate(size: 100, maxBytes: 100), "正好等于上限还不算超")
        XCTAssertTrue(AgentLog.shouldRotate(size: 101, maxBytes: 100))
    }

    func testRotateMovesTheOldFileAndLeavesAFreshOne() throws {
        let url = logURL()
        let old = try write(200, to: url)
        XCTAssertTrue(try AgentLog.rotateIfNeeded(path: url.path, maxBytes: 100))
        XCTAssertEqual(try String(contentsOf: logURL("agent.log\(AgentLog.rotatedSuffix)"), encoding: .utf8), old)
        XCTAssertEqual(AgentLog.fileSize(url.path), 0, "新文件得是空的，否则等于没轮转")

        XCTAssertFalse(try AgentLog.rotateIfNeeded(path: url.path, maxBytes: 100), "空文件不该再来一次")
    }

    /// 只留一份旧的：轮转次数多了不该攒出 agent.log.2 / .3
    func testRotateKeepsExactlyOneOldCopy() throws {
        let url = logURL()
        try write(300, to: url, filler: "A")
        XCTAssertTrue(try AgentLog.rotateIfNeeded(path: url.path, maxBytes: 100))
        try write(300, to: url, filler: "B")
        XCTAssertTrue(try AgentLog.rotateIfNeeded(path: url.path, maxBytes: 100))

        let newer = try String(contentsOf: logURL("agent.log\(AgentLog.rotatedSuffix)"), encoding: .utf8)
        XCTAssertTrue(newer.allSatisfy { $0 == "B" }, "旧的那一份该被新的盖掉：\(newer.prefix(3))")
        XCTAssertFalse(FileManager.default.fileExists(atPath: logURL("agent.log\(AgentLog.rotatedSuffix).1").path))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)),
                       ["agent.log", "agent.log\(AgentLog.rotatedSuffix)"])
    }

    /// 量不到（文件还没建）就当没超限，别在第一次起进程时报错
    func testMissingFileIsNotRotated() throws {
        XCTAssertNil(AgentLog.fileSize(logURL("nope.log").path))
        XCTAssertFalse(try AgentLog.rotateIfNeeded(path: logURL("nope.log").path, maxBytes: 1))
    }

    /// plist 必须真的把 --log-file 传进去：漏了的话轮转代码一行都不会跑，而且看不出来
    func testPlistHandsTheLogFileToServe() throws {
        let paths = VaultPaths(dir: dir)
        let text = try LaunchAgent.plistText(paths: paths, executable: "/usr/local/bin/keyland",
                                            environment: [:])
        XCTAssertTrue(text.contains("<string>--log-file</string>"), text)
        XCTAssertTrue(text.contains("<string>\(paths.agentLogURL.path)</string>"), text)
    }
}
