import XCTest
@testable import KeylandCore

/// 定期 job（DESIGN §2 / §6.2 / §8）。钉的是用户会察觉的那几件事：
/// 到档提醒一次、发过不刷屏、续期之后能重新提醒、跑完下一次排在什么时候、
/// 失败不把 job 卡死。至于 SQL 长什么样，不在这里管。
final class JobsTests: XCTestCase {
    private var dirs: [URL] = []
    private let kekBytes = Data((0..<32).map { UInt8($0 &+ 29) })
    private let now = 1_800_000_000

    private func makeVault() throws -> Vault {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keyland-jobs-test-\(UUID().uuidString)")
        dirs.append(dir)
        return try Vault(paths: VaultPaths(dir: dir), keys: StaticKEKProvider(kek: kekBytes))
    }

    private func runner(_ vault: Vault, _ sink: CollectedNotifier,
                        prune: ((Int, Int) throws -> [URL])? = nil) -> JobRunner {
        JobRunner(vault: vault,
                  backups: BackupStore(paths: VaultPaths(dir: vault.paths.dir), installTag: "test"),
                  notifier: sink,
                  prune: prune)
    }

    /// 改到期时间没有 CLI 开关（§13 记着这事），测试就直接改那一列。
    private func setExpiry(_ vault: Vault, name: String, to value: Int?) throws {
        try vault.db.run("UPDATE item SET expires_at = ? WHERE name = ?",
                         [value.map { Bind.int($0) } ?? .null, .text(name)])
    }

    /// 只留到期那一类 job：备份清理是 7 天一轮，混进来只会让"这次跑了几行"的断言绕弯路。
    private func onlyExpiry(_ vault: Vault) throws {
        try vault.ensureJobs(now: now)
        try vault.db.run("DELETE FROM job WHERE kind <> 'expiry-scan'")
    }

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
    }

    /// update-check 会真去问 GitHub —— 单测里不跑它（网络不是被测物；那条路在 CLI 端到端里验）。
    private func withoutNetworkJobs(_ vault: Vault) throws {
        try vault.db.run("DELETE FROM job WHERE kind = 'update-check'")
    }

    // MARK: - 排期

    func testEnsureJobsIsIdempotentAndKeepsSchedule() throws {
        let vault = try makeVault()
        XCTAssertEqual(try vault.ensureJobs(now: now), JobKind.allCases.count, "每个种类各插一行")
        XCTAssertEqual(Set(try vault.allJobs().map(\.kindRaw)), Set(JobKind.allCases.map(\.rawValue)))
        let first = try vault.allJobs().map(\.runAt)

        // 三天后再启动：不能把排期拨回当下，否则"定期"就成了"每次启动都跑一遍"
        XCTAssertEqual(try vault.ensureJobs(now: now + 3 * 86400), 0)
        XCTAssertEqual(try vault.allJobs().map(\.runAt), first)
    }

    func testTickRunsEachDueJobOnceAndReschedules() throws {
        let vault = try makeVault()
        try vault.ensureJobs(now: now)
        try withoutNetworkJobs(vault)   // 这条要 tick，别把 GitHub 拉进来
        let sink = CollectedNotifier()
        let pruned = [URL(fileURLWithPath: "/tmp/a.klb"), URL(fileURLWithPath: "/tmp/b.klb")]
        var asked: [(Int, Int)] = []
        let r = runner(vault, sink) { l, c in
            asked.append((l, c))
            return pruned
        }

        let lines = try r.tick(now: now)
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(asked.count, 1, "清理只该被问一次")
        XCTAssertEqual(asked.first?.0, BackupRetention.local, "清理要用那两个保留数，别自己另定一套")
        XCTAssertEqual(asked.first?.1, BackupRetention.cloud)
        XCTAssertTrue(lines.contains("备份清理：删掉 2 份最旧的（本地留 14、云端留 7）"), "\(lines)")

        let byKind = Dictionary(uniqueKeysWithValues: try vault.allJobs().map { ($0.kindRaw, $0) })
        XCTAssertEqual(byKind["expiry-scan"]?.runAt, now + 6 * 3600)
        XCTAssertEqual(byKind["backup-prune"]?.runAt, now + 7 * 24 * 3600)
        for j in try vault.allJobs() {
            XCTAssertEqual(j.status, .pending, "定期 job 跑完回到 pending，不等人来收")
            XCTAssertEqual(j.attempts, 1)
            XCTAssertNil(j.lastError)
        }
        XCTAssertEmpty(try r.tick(now: now), "同一刻不该再跑一遍")
    }

    func testTwoRunnersDoNotRunTheSameJobTwice() throws {
        // 常驻的 serve 与手跑的 `keyland jobs run` 可能同时醒着：谁把那一行从 pending 改成
        // running 谁跑（§2）。所以两轮 claim 拿到的是两行，第三轮什么都拿不到。
        let vault = try makeVault()
        try vault.ensureJobs(now: now)
        // 每个种类一行、一行只能被抢一次（谁改 running 谁跑）。种类会加（现在三个），
        // 断言按 JobKind.allCases 走 —— 钉死"两类"是给自己埋雷。
        var seen = Set<Int>()
        var claimed: [Job] = []
        while let j = try vault.claimJob(now: now) {
            XCTAssertFalse(seen.contains(j.id), "同一行不能被抢两次")
            seen.insert(j.id)
            claimed.append(j)
        }
        XCTAssertEqual(claimed.count, JobKind.allCases.count, "都 running 了，不该再有下一次")
        try vault.finishJob(id: claimed[0].id, nextRunAt: now + 60, error: nil)
        XCTAssertNil(try vault.claimJob(now: now), "没到点的行不能被抢")
        XCTAssertNotNil(try vault.claimJob(now: now + 60))
    }

    // MARK: - 到期档位

    func testStageBoundaries() {
        let d = 86400
        XCTAssertNil(ExpiryScan.stage(nil, now: now), "没设到期时间不参与提醒")
        XCTAssertNil(ExpiryScan.stage(now + 8 * d, now: now))
        XCTAssertEqual(ExpiryScan.stage(now + 7 * d, now: now), .week, "正好 7 天算进窗口（跟 Expiry.state 一致）")
        XCTAssertEqual(ExpiryScan.stage(now + 3 * d, now: now), .week)
        XCTAssertEqual(ExpiryScan.stage(now + d + 1, now: now), .week)
        XCTAssertEqual(ExpiryScan.stage(now + d, now: now), .day, "进了 1 天窗口就报 1 天那档，不再报 7 天")
        XCTAssertEqual(ExpiryScan.stage(now + 60, now: now), .day)
        XCTAssertEqual(ExpiryScan.stage(now, now: now), .past, "正好等于现在算已过期")
        XCTAssertEqual(ExpiryScan.stage(now - d, now: now), .past)
    }

    func testScanRemindsOncePerStageAndSaysSoInItsLine() throws {
        let vault = try makeVault()
        let d = 86400
        _ = try vault.addItem(slug: "default", kind: .token, name: "WEEK_ONE", value: Data("v1".utf8),
                              expiresAt: now + 6 * d)
        _ = try vault.addItem(slug: "default", kind: .token, name: "DAY_ONE", value: Data("v2".utf8),
                              expiresAt: now + 12 * 3600)
        _ = try vault.addItem(slug: "default", kind: .token, name: "NO_EXPIRY", value: Data("v3".utf8))
        _ = try vault.addItem(slug: "work", kind: .token, name: "ALREADY_PAST", value: Data("v4".utf8),
                              expiresAt: now - 3 * d)
        try onlyExpiry(vault)
        let sink = CollectedNotifier()
        let r = runner(vault, sink) { _, _ in [] }

        var lines = try r.tick(now: now)   // 只有 expiry-scan 到点（prune 排的不在这里管）
        XCTAssertEqual(sink.collected.count, 3, "不过期那条不该提醒")
        XCTAssertEqual(sink.collected.map(\.title).sorted(),
                       ["keyland：ALREADY_PAST 已经过期",
                        "keyland：DAY_ONE 一天内要到期",
                        "keyland：WEEK_ONE 一周内要到期"])
        XCTAssertTrue(sink.collected.contains { $0.body.contains("work/dev") && $0.body.contains("已过期 3 天") },
                      "\(sink.collected)")
        XCTAssertTrue(sink.collected.contains { $0.body.contains("还剩 12 小时") }, "\(sink.collected)")
        XCTAssertTrue(lines.contains("到期扫描：3 条要留意，这次新提醒 3 条"), "\(lines)")

        // 再跑一轮：一条都不能再发（不刷屏是这条 job 的全部意义）
        lines = try r.tick(now: now + 6 * 3600)
        XCTAssertEqual(lines, ["到期扫描：3 条要留意，这次新提醒 0 条"])
        XCTAssertEqual(sink.collected.count, 3)
    }

    func testExtendingAnItemResetsTheReminder() throws {
        let vault = try makeVault()
        let d = 86400
        _ = try vault.addItem(slug: "default", kind: .token, name: "ROTATING", value: Data("v".utf8),
                              expiresAt: now + 2 * d)
        try onlyExpiry(vault)
        let sink = CollectedNotifier()
        let r = runner(vault, sink) { _, _ in [] }
        _ = try r.tick(now: now)
        XCTAssertEqual(sink.collected.count, 1)

        // 往后推 20 天：现在哪儿都不档上了，所以不该有新提醒
        try setExpiry(vault, name: "ROTATING", to: now + 20 * d)
        XCTAssertEqual(try r.tick(now: now + 6 * 3600), ["到期扫描：0 条要留意，这次新提醒 0 条"])
        XCTAssertEqual(sink.collected.count, 1)

        // 两周后它又只剩 6 天了 —— 键里带着到期时间，所以这一轮要重新提醒
        XCTAssertEqual(try r.tick(now: now + 14 * d), ["到期扫描：1 条要留意，这次新提醒 1 条"])
        XCTAssertEqual(sink.collected.count, 2)
        XCTAssertEqual(sink.collected.last?.title, "keyland：ROTATING 一周内要到期")
    }

    func testExpiringFromPastStillLandsInThePastStage() throws {
        let vault = try makeVault()
        _ = try vault.addItem(slug: "default", kind: .token, name: "OLD", value: Data("v".utf8),
                              expiresAt: now - 10)
        try onlyExpiry(vault)
        let sink = CollectedNotifier()
        _ = try runner(vault, sink) { _, _ in [] }.tick(now: now)
        XCTAssertEqual(sink.collected.map(\.title), ["keyland：OLD 已经过期"])
    }

    // MARK: - 失败路径

    func testUnknownKindFailsAndWaitsInsteadOfLooping() throws {
        let vault = try makeVault()
        try vault.db.run("INSERT INTO job(kind, payload, run_at, status, attempts, created_at) "
            + "VALUES('telemetry', NULL, ?, 'pending', 0, ?)", [.int(now), .int(now)])
        let sink = CollectedNotifier()
        let r = runner(vault, sink) { _, _ in [] }

        let lines = try r.tick(now: now)
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines[0].contains("telemetry"), "\(lines)")
        XCTAssertTrue(lines[0].contains("不认识的 job 类型"), "\(lines)")
        let j = try vault.allJobs().first!
        XCTAssertEqual(j.status, .pending, "失败不再写死 failed（issue #1）：回 pending、推后重试")
        XCTAssertNotNil(j.lastError)
        XCTAssertEqual(j.runAt, now + 3600, "失败也得把下次推开，不能每一轮都撞同一块石头")
        XCTAssertEmpty(try r.tick(now: now), "推开之后同一刻不该再跑")
    }

    // MARK: - 菜单要的那个"要留意"数

    func testWatchablesIgnoreWhetherWeAlreadyReminded() throws {
        let vault = try makeVault()
        _ = try vault.addItem(slug: "default", kind: .token, name: "SOON", value: Data("v".utf8),
                              expiresAt: now + 2 * 86400)
        try onlyExpiry(vault)
        let sink = CollectedNotifier()
        _ = try runner(vault, sink) { _, _ in [] }.tick(now: now)

        let watch = ExpiryScan.watchables(try vault.items(), now: now)
        XCTAssertEqual(watch.map(\.item.name), ["SOON"], "发过提醒不等于菜单里就不显示了")
    }
    /// issue #1：失败的 job 要**还会被捞起来**（回 pending + 推后 5 分钟），不是写死 failed 就没人管；
    /// 老库遗留的 failed 行也要复活，不另插重复行。
    func testFailedJobRetriesAndLegacyFailedRowsRevive() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kl-jobs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let vault = try Vault(paths: VaultPaths(dir: dir), keys: StaticKEKProvider(kek: kekBytes))
        let t = Util.now()
        try vault.ensureJobs(now: t)

        // 抢一个，失败收尾 → 回 pending、记 last_error、run_at 推后
        let job = try XCTUnwrap(vault.claimJob(now: t))
        try vault.finishJob(id: job.id, nextRunAt: t + 60, error: "boom")
        let row = try XCTUnwrap(vault.db.rows("SELECT status, run_at, last_error FROM job WHERE id = ?", [.int(job.id)]).first)
        XCTAssertEqual(row.text("status"), "pending", "失败要回 pending（issue #1）")
        XCTAssertEqual(row.text("last_error"), "boom")
        XCTAssertGreaterThanOrEqual(row.int("run_at") ?? 0, t + 300, "run_at 至少推后 5 分钟，到点照跑")

        // 老库留下的 failed 行：复活成 pending，不另插重复行
        try vault.db.run("UPDATE job SET status = 'failed' WHERE id = ?", [.int(job.id)])
        func rowsForKind() throws -> [(id: Int, status: String)] {
            try vault.db.rows("SELECT id, status FROM job WHERE kind = ?", [.text(job.kind?.rawValue ?? "")])
                .map { ($0.int("id") ?? 0, $0.text("status") ?? "") }
        }
        let before = try rowsForKind().count
        try vault.ensureJobs(now: t + 500)
        let after = try rowsForKind()
        XCTAssertEqual(after.count, before, "不该多插重复行")
        XCTAssertEqual(after.first?.status, "pending", "failed 残行要复活成 pending")
    }
}

private func XCTAssertEmpty<T>(_ value: [T], _ message: String = "", file: StaticString = #filePath,
                               line: UInt = #line) {
    XCTAssertTrue(value.isEmpty, message.isEmpty ? "应该是空的，实际 \(value)" : "\(message)：\(value)",
                  file: file, line: line)
}
