import Foundation
import Darwin

/// 认证失败的审计。为什么要节流：一个把 token 配错的脚本（或者随便扫本机端口的人）几秒就能往
/// `audit` 表塞几万行 —— 这张表没有保留期，写进去就是永久的，真要看的那一行会被埋掉。
/// 所以**同一种**失败 60 秒内只落一行，其余只计数，下一行落地时把数字带出来。
///
/// 只从 agent 的串行 `work` 队列上调（`Vault` 本身也不加锁）；那把锁是给"以后有人从别的线程调"兜底。
public final class AuthFailureLog: @unchecked Sendable {
    public static let cooldown = 60

    private let vault: Vault
    private let lock = NSLock()
    private var lastReason = ""
    private var lastAt = 0
    private var suppressed = 0

    public init(vault: Vault) { self.vault = vault }

    /// 这一条写不写库由这里定，调用方不用管窗口。`reason` 里**不许**出现任何凭据材料
    /// （哪怕是前几位）—— 审计表在备份与 `keyland audit` 里都是明文可见的。
    public func record(actor: String, reason: String, now: Int = Util.now()) {
        lock.lock(); defer { lock.unlock() }
        if reason == lastReason, now - lastAt < Self.cooldown {
            suppressed += 1
            return
        }
        var detail = reason
        if suppressed > 0 {
            detail += "（同一个 \(Self.cooldown) 秒窗口里另合并了 \(suppressed) 条同样的失败）"
        }
        vault.recordAudit(actor: actor, action: AuditAction.authFail, project: nil, item: nil, kind: nil,
                          ok: false, detail: detail)
        lastReason = reason
        lastAt = now
        suppressed = 0
    }
}

/// UDS 连进来的进程是谁。文件权限 0600 已经挡住了别的用户，这一道挡的是另一类事：
/// 数据目录被 rsync / 磁盘还原改了属主，或者 socket 路径被软链到别人目录下的同名文件 ——
/// 那时"文件权限即凭据"这句话已经不成立了。
///
/// 读不到对端身份就**拒**，不是"算了放过"：这是凭据缺失。真在这条上栽了，日志与审计会明说
/// 是 `getpeereid` 失败，不会让人去查半天 token。
public enum PeerCredentials {
    /// 对端 euid；fd 不是 unix stream socket（或内核不给）时 nil
    public static func peerUID(_ fd: Int32) -> uid_t? {
        var euid = uid_t(0)
        var egid = gid_t(0)
        return getpeereid(fd, &euid, &egid) == 0 ? euid : nil
    }

    /// 放行给 nil；否则一句能直接写进审计与日志的话（不含任何凭据）
    public static func rejection(_ peer: uid_t?, ours: uid_t = getuid()) -> String? {
        guard let peer else { return "读不到对端 uid（getpeereid 失败）" }
        return peer == ours ? nil : "对端 uid \(peer) 与本机 uid \(ours) 不一致"
    }
}
