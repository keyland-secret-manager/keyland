import XCTest
@testable import KeylandCore

/// 删除时"装出去的副本"识别：**内容哈希认亲** —— 和库里这份一致才算我们的副本，改过的文件不碰。
final class InstalledCopiesTests: XCTestCase {
    private var dirs: [URL] = []
    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
    }

    private func tmpDir() -> URL {
        let d = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kl-copies-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        dirs.append(d)
        return d
    }

    func testMatchingRecognizesOurCopiesOnly() throws {
        let home = tmpDir()
        let cloud = tmpDir()
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".ssh"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloud.appendingPathComponent("keyland/ssh"),
                                                withIntermediateDirectories: true)
        let pem = Data("PRIVATE-KEY-BYTES".utf8)
        let pub = "ssh-ed25519 AAAA… me"

        // 三个落点：私钥（一致）、~/.ssh 公钥（一致）、iCloud 公钥（**被人改过**）
        try pem.write(to: home.appendingPathComponent(".ssh/id_x"))
        try (pub + "\n").write(to: home.appendingPathComponent(".ssh/id_x.pub"), atomically: true, encoding: .utf8)
        try "ssh-ed25519 BBBB… 被改过\n".write(
            to: cloud.appendingPathComponent("keyland/ssh/id_x.pub"), atomically: true, encoding: .utf8)

        let copies = SSHKey.installedCopies(name: "id_x", privatePEM: pem, publicLine: pub,
                                            home: home.path, cloudDir: cloud)
        XCTAssertEqual(copies.count, 3, "\(copies)")
        let byKind = Dictionary(uniqueKeysWithValues: copies.map { ($0.kind, $0.matches) })
        XCTAssertEqual(byKind["私钥 ~/.ssh"], true)
        XCTAssertEqual(byKind["公钥 ~/.ssh"], true)
        XCTAssertEqual(byKind["公钥 iCloud"], false, "内容不一样的文件绝不算我们的副本")

        // **另一把** key（不同材料）：盘上没它的副本
        let none = SSHKey.installedCopies(name: "id_y", privatePEM: Data("OTHER-KEY".utf8), publicLine: pub,
                                          home: home.path, cloudDir: cloud)
        XCTAssertTrue(none.isEmpty, "\(none)")
    }

    /// 私钥文件被用户换过内容 → 不算副本（删条目时不会带着它走）。
    func testModifiedPrivateKeyIsNotOurs() throws {
        let home = tmpDir()
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".ssh"),
                                                withIntermediateDirectories: true)
        try Data("NOT-THE-SAME".utf8).write(to: home.appendingPathComponent(".ssh/id_z"))
        let copies = SSHKey.installedCopies(name: "id_z", privatePEM: Data("REAL".utf8), publicLine: "",
                                            home: home.path, cloudDir: tmpDir())
        XCTAssertEqual(copies.count, 1)
        XCTAssertFalse(copies[0].matches)
    }

    /// 换名装的副本（~/.ssh/id_x-1）也要认得出来 —— 认亲只看内容哈希，不看文件名。
    func testRenamedInstallIsStillFound() throws {
        let home = tmpDir()
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".ssh"),
                                                withIntermediateDirectories: true)
        let pem = Data("RENAMED-COPY".utf8)
        try pem.write(to: home.appendingPathComponent(".ssh/id_x-1"))
        let copies = SSHKey.installedCopies(name: "id_x", privatePEM: pem, publicLine: "",
                                            home: home.path, cloudDir: tmpDir())
        XCTAssertTrue(copies.contains { $0.path.hasSuffix("id_x-1") && $0.matches }, "\(copies)")
    }
}
