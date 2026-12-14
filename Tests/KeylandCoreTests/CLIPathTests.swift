import XCTest
@testable import KeylandCore

final class CLIPathTests: XCTestCase {
    private func tmpDir() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kl-clipath-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testEnsureLinksAndLeavesForeignLinksAlone() throws {
        let root = try tmpDir()
        let bin = root.appendingPathComponent("my-keyland")   // 冒充"正在跑的这份"
        try "x".write(to: bin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        let pathDir = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: pathDir, withIntermediateDirectories: true)

        let st = CLIPath.ensure(me: bin.path, env: ["PATH": pathDir.path],
                                testDirs: [pathDir.path], testZshrc: root.appendingPathComponent("zshrc").path)
        XCTAssertTrue(st.ok, st.message)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: pathDir.appendingPathComponent("keyland").path),
                       bin.path)

        // 再跑 = 幂等
        let again = CLIPath.ensure(me: bin.path, env: ["PATH": pathDir.path],
                                   testDirs: [pathDir.path], testZshrc: root.appendingPathComponent("zshrc").path)
        XCTAssertTrue(again.ok)

        // PATH 上有别的 keyland（真文件，不是我们的链）→ 不动它
        let otherDir = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
        let foreign = otherDir.appendingPathComponent("keyland")
        try "y".write(to: foreign, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: foreign.path)
        let foreignStatus = CLIPath.ensure(me: bin.path, env: ["PATH": otherDir.path],
                                           testDirs: [pathDir.path],
                                           testZshrc: root.appendingPathComponent("zshrc").path)
        XCTAssertFalse(foreignStatus.ok)
        XCTAssertEqual(try String(contentsOf: foreign, encoding: .utf8), "y")   // 没被动过
    }

    /// ~/.local/bin 路线要补 zshrc，且**只补一次**（重复跑不写重）。
    func testZshrcLineIsIdempotent() throws {
        let root = try tmpDir()
        let zshrc = root.appendingPathComponent("zshrc").path
        XCTAssertTrue(CLIPath.ensureZshrcLine(path: zshrc))
        XCTAssertFalse(CLIPath.ensureZshrcLine(path: zshrc))
        let text = try String(contentsOfFile: zshrc, encoding: .utf8)
        XCTAssertEqual(text.components(separatedBy: "# keyland").count, 2)
    }
}
