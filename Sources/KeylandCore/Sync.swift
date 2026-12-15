import Foundation

// 多设备同步：**以备份为单位，不搬 SQLite**。
//
// 为什么不直接同步 `vault.db`：SQLite 文件经 iCloud Drive 或任何文件同步都会被撕成两半
// （-wal/-shm、两边同时写、"优化存储"把文件腾掉成占位），文档里记过这个教训。`.klb` 容器
// 不一样 —— 它是一份写完就不动的全量快照，谁拷来拷去都不会坏，同步单位就是它。
//
// 模型（丑话说在前面，docs/backup.md 里也是这套话）：
//   push = 本机出一份 .klb（和 `keyland backup` 同一个容器、同一套口令规矩）+ 拷去 iCloud 的 keyland/
//   pull = 云端最新那份（或 --file 指的那份）→ merge 进本地：
//          新条目写入；同名同环境同 kind 值相同的跳过；**值不同的记冲突、本地赢**（不覆盖）
//   所以这不是"两边随便改"的实时同步：同一条在两台机器上都改过，得人来看冲突列表，
//   要以对方为准就 `keyland restore 那份.klb --replace`（动手前会先做 pre-restore 快照）。
//
// push 不自动跑：备份要口令 / KEK，没人看着的定时器里拿不到（`backup` 那边的规矩）。

public struct SyncStatus: Sendable {
    /// 这台机器有没有云目录（没开 iCloud Drive 就没有）。给过 `cloudRoot` 的测试永远 true。
    public let cloudAvailable: Bool
    /// 云端 `keyland/` 里的 `.klb`，新的在前。
    public let cloudFiles: [URL]
    /// 本地 `backups/` 里的，新的在前。
    public let localFiles: [URL]
    public let lastPushAt: Int?
    public let lastPullAt: Int?
}

public enum Sync {
    /// 出一份快照、封好、写本地、拷云端、按保留数清旧的。库里 meta 记下 push 的时间。
    @discardableResult
    public static func push(vault: Vault, store: BackupStore,
                            key: Data, kdf: BackupKDF, rounds: UInt32, salt: Data?,
                            keepLocal: Int = BackupRetention.local,
                            keepCloud: Int = BackupRetention.cloud, toCloud: Bool = true,
                            only: ((Item) -> Bool)? = nil) throws
        -> (local: URL, cloud: URL?, items: Int) {
        let manifest = try Backup.snapshot(of: vault, only: only)
        let bytes = try Backup.seal(manifest, key: key, kdf: kdf, rounds: rounds, salt: salt)
        let local = try store.write(bytes, prefix: "keyland")
        let cloud = toCloud ? try store.copyToCloud(local, keep: keepCloud) : nil
        _ = try store.prune(keepLocal: keepLocal, keepCloud: keepCloud)
        try vault.setMeta("sync:last-push", String(Util.now()))
        return (local, cloud, manifest.items.count)
    }

    /// 拉一份下来并 merge 进本地。`file` 不给就用云端最新那份；iCloud 上的占位文件先下载。
    /// `dryRun` 走 `restore` 的同一条路，只报不动手，也不记 last-pull。
    public static func pull(vault: Vault, store: BackupStore, key: Data,
                           file: URL? = nil, dryRun: Bool = false, prefer: [String: String] = [:]) throws
        -> (source: URL, report: Backup.RestoreReport, items: Int) {
        let source: URL
        if let file {
            source = file
        } else {
            guard let newest = try store.cloudList().first else {
                throw KeylandError("iCloud 的 keyland/ 里没有备份 —— 先在另一台机器上 keyland sync push"
                                   + "（或者 --file 指一份本地 .klb）")
            }
            source = newest
        }
        try BackupStore.ensureDownloaded(source)
        guard let bytes = FileManager.default.contents(atPath: source.path) else {
            throw KeylandError("读不到 \(source.path)")
        }
        let manifest = try Backup.open(bytes, key: key)
        let report = try Backup.restore(manifest, into: vault, mode: .merge, dryRun: dryRun, prefer: prefer)
        if !dryRun { try vault.setMeta("sync:last-pull", String(Util.now())) }
        return (source, report, manifest.items.count)
    }

    /// 两边各几份、上次 push/pull 什么时候（库里 meta 记着，换 .klb 不带这个 —— 它是本机的账）。
    public static func status(vault: Vault, store: BackupStore) throws -> SyncStatus {
        SyncStatus(cloudAvailable: store.cloudKeyland != nil,
                   cloudFiles: try store.cloudList(),
                   localFiles: try store.list(),
                   lastPushAt: try vault.metaValue("sync:last-push").flatMap(Int.init),
                   lastPullAt: try vault.metaValue("sync:last-pull").flatMap(Int.init))
    }
}
