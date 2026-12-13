import XCTest
@testable import KeylandCore

/// 多设备同步（Sync.swift）：以备份为单位，不搬 SQLite。钉的那几件事：
/// push 两边都落盘且有账、pull 只添不覆盖（同名不同值 = 冲突、本地赢）、
/// dry-run 不动手也不记账、云端没备份时报人话、新条目跨机器能到。
///
/// 云端**必须**是临时目录（`BackupStore.cloudRoot` 就是为这个留的口子）：
/// 对着真 iCloud Drive 跑一次单测，用户云端的真备份就没了。
final class SyncTests: XCTestCase {
    private var dirs: [URL] = []
    private var cloud: URL!
    private let kekA = Data((0..<32).map { UInt8($0 &+ 11) })
    private let kekB = Data((0..<32).map { UInt8($0 &+ 77) })
    /// 跨机器的钥匙走口令派生（KEK 派生换机器解不开 —— 那正是 sync 的场景）。
    /// 轮数压到 100：测的是行为，不是 PBKDF2 的速度。
    private let salt = Data(repeating: 7, count: Backup.saltSize)
    private lazy var key = Backup.deriveKey(passphrase: "correct horse battery staple 123", salt: salt, rounds: 100)

    override func setUp() {
        super.setUp()
        cloud = scratch("cloud")
    }

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
    }

    private func scratch(_ prefix: String) -> URL {
        let d = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keyland-sync-\(prefix)-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        dirs.append(d)
        return d
    }

    /// 一台"机器"：自己的数据目录、自己的 KEK；云目录是共享的那个。
    private func machine(kek: Data) throws -> (Vault, BackupStore) {
        let paths = VaultPaths(dir: scratch("machine"))
        let vault = try Vault(paths: paths, keys: StaticKEKProvider(kek: kek))
        return (vault, BackupStore(paths: paths, installTag: vault.installId ?? "t", cloudRoot: cloud))
    }

    private func push(_ vault: Vault, _ store: BackupStore) throws -> (local: URL, cloud: URL?, items: Int) {
        try Sync.push(vault: vault, store: store, key: key, kdf: .pbkdf2SHA512, rounds: 100, salt: salt)
    }

    // MARK: -

    func testPushWritesBothSidesAndRecordsMeta() throws {
        let (a, storeA) = try machine(kek: kekA)
        _ = try a.addItem(slug: "default", kind: .token, name: "GH", value: Data("v1".utf8))
        let (local, cloudCopy, items) = try push(a, storeA)
        XCTAssertEqual(items, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: local.path))
        let c = try XCTUnwrap(cloudCopy, "有云目录就该拷上去")
        XCTAssertTrue(FileManager.default.fileExists(atPath: c.path))
        let s = try Sync.status(vault: a, store: storeA)
        XCTAssertTrue(s.cloudAvailable)
        XCTAssertEqual(s.cloudFiles.count, 1)
        XCTAssertEqual(s.localFiles.count, 1)
        XCTAssertNotNil(s.lastPushAt)
        XCTAssertNil(s.lastPullAt)
    }

    func testPullMergesWritesNewAndKeepsLocalOnConflict() throws {
        // A 推一条 → B 拉过去（B 是另一台机器：自己的 KEK）
        let (a, storeA) = try machine(kek: kekA)
        _ = try a.addItem(slug: "default", kind: .token, name: "GH", value: Data("v1".utf8))
        _ = try push(a, storeA)
        let (b, storeB) = try machine(kek: kekB)
        let first = try Sync.pull(vault: b, store: storeB, key: key)
        XCTAssertEqual(first.report.written, 1)
        XCTAssertEqual(try b.items().count, 1)
        XCTAssertNotNil(try Sync.status(vault: b, store: storeB).lastPullAt)
        // 等过这一秒再推：备份文件名就 1 秒粒度，同一秒里两台都推了"哪个新"分不出来
        Thread.sleep(forTimeInterval: 1.1)
        // B 改了 GH、又加了自己的一条；A 也改了 GH —— 再拉回 A：新条目写入，GH 记冲突、本地赢
        let ghB = try XCTUnwrap(try b.item(slug: "default", name: "GH", kind: .token, environment: Environment.default))
        _ = try b.update(item: ghB, to: Data("b-side".utf8), reason: "B 改的")
        _ = try b.addItem(slug: "default", kind: .token, name: "B_ONLY", value: Data("x".utf8))
        _ = try push(b, storeB)

        let ghA = try XCTUnwrap(try a.item(slug: "default", name: "GH", kind: .token, environment: Environment.default))
        _ = try a.update(item: ghA, to: Data("a-side".utf8), reason: "A 改的")
        let back = try Sync.pull(vault: a, store: storeA, key: key)
        XCTAssertEqual(back.report.written, 1, "B_ONLY 该写进来")
        XCTAssertEqual(back.report.conflicts.count, 1, "GH 两边都改过：一条冲突")
        XCTAssertTrue(back.report.conflicts[0].contains("GH"), back.report.conflicts[0])
        let after = try XCTUnwrap(try a.item(slug: "default", name: "GH", kind: .token, environment: Environment.default))
        XCTAssertEqual(try String(decoding: a.reveal(item: after, actor: "test"), as: UTF8.self),
                       "a-side", "冲突时本地赢，不该被云端盖掉")
    }

    func testPullDryRunTouchesNothing() throws {
        let (a, storeA) = try machine(kek: kekA)
        _ = try a.addItem(slug: "default", kind: .token, name: "GH", value: Data("v1".utf8))
        _ = try push(a, storeA)
        let (b, storeB) = try machine(kek: kekB)
        let r = try Sync.pull(vault: b, store: storeB, key: key, dryRun: true)
        XCTAssertTrue(r.report.dryRun)
        XCTAssertEqual(r.report.written, 1, "dry-run 报得和真跑一样")
        XCTAssertEqual(try b.items().count, 0, "dry-run 不该写库")
        XCTAssertNil(try b.metaValue("sync:last-pull"), "dry-run 不该记账")
    }

    func testPullWithoutCloudGivesHumanError() throws {
        let (b, storeB) = try machine(kek: kekB)
        XCTAssertThrowsError(try Sync.pull(vault: b, store: storeB, key: key)) { err in
            XCTAssertTrue("\(err)".contains("sync push"), "报错得说清楚下一步干什么：\(err)")
        }
    }

    func testPullFromExplicitFile() throws {
        // 没有云也能同步：A 出的 .klb 拿 U 盘拷过去，B 用 --file 指它
        let (a, storeA) = try machine(kek: kekA)
        _ = try a.addItem(slug: "default", kind: .token, name: "GH", value: Data("v1".utf8))
        let (local, _, _) = try push(a, storeA)
        let (b, storeB) = try machine(kek: kekB)
        let r = try Sync.pull(vault: b, store: storeB, key: key, file: local)
        XCTAssertEqual(r.report.written, 1)
        XCTAssertEqual(try b.items().count, 1)
    }
}
