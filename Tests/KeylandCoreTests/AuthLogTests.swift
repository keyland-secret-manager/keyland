import XCTest
@testable import KeylandCore

/// 认证失败要留痕，但留痕不能把审计表变成垃圾场。
final class AuthLogTests: XCTestCase {
    private var dirs: [URL] = []
    private let kekBytes = Data((0..<32).map { UInt8($0 &+ 31) })
    private let bearer = "kl-test-bearer-8d1c"

    private func makeVault() throws -> Vault {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keyland-auth-test-\(UUID().uuidString)")
        dirs.append(dir)
        return try Vault(paths: VaultPaths(dir: dir), keys: StaticKEKProvider(kek: kekBytes),
                         bearers: FileBearerStore(url: dir.appendingPathComponent("bearer.key")))
    }

    private func request(_ token: String?, scheme: String = "Bearer") -> HTTPRequest {
        var headers: [String: String] = [:]
        if let token { headers["authorization"] = "\(scheme) \(token)" }
        return HTTPRequest(method: "GET", path: "/api/v4/secrets", query: ["projectId": "default"],
                           headers: headers, body: Data())
    }

    private func authFails(_ vault: Vault) throws -> [AuditRow] {
        try vault.recentAudit(limit: 200).filter { $0.action == AuditAction.authFail }
    }

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
    }

    // MARK: - 三种被拒分开说

    func testBearerRejectReasonNamesTheThreeCases() {
        XCTAssertEqual(AgentRouter.bearerRejectReason(request(nil)), "TCP 401：缺 Authorization")
        XCTAssertEqual(AgentRouter.bearerRejectReason(request("sekret123", scheme: "Basic")),
                       "TCP 401：Authorization 不是 Bearer 方案")
        XCTAssertEqual(AgentRouter.bearerRejectReason(request("sekret123")), "TCP 401：bearer 不匹配")
    }

    func testWrongBearerWritesOneRowAndNoneOfTheToken() throws {
        let vault = try makeVault()
        let router = AgentRouter(vault: vault, bearer: bearer)
        let res = router.handle(request("sekret123"), transport: .tcp)
        XCTAssertEqual(res.status, 401)
        let rows = try authFails(vault)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].actor, "http:tcp")
        XCTAssertFalse(rows[0].ok)
        XCTAssertTrue(rows[0].detail?.contains("bearer 不匹配") == true, rows[0].detail ?? "nil")
        XCTAssertFalse(rows[0].detail?.contains("sekret123") == true,
                       "被试的那个串不该原样躺在审计里：\(rows[0].detail ?? "nil")")
    }

    /// 健康检查是匿名的（`keyland url` 靠它探活），别让它变成刷审计或误报失败的入口
    func testAnonymousHealthCheckNeitherFailsNorAudits() throws {
        let vault = try makeVault()
        let router = AgentRouter(vault: vault, bearer: bearer)
        let res = router.handle(HTTPRequest(method: "GET", path: "/v1/health", query: [:], headers: [:],
                                           body: Data()),
                                transport: .tcp)
        XCTAssertEqual(res.status, 200)
        XCTAssertTrue(try authFails(vault).isEmpty)
    }

    // MARK: - 合并窗口

    func testBurstOfTheSameFailureCollapsesAndReportsTheCount() throws {
        let vault = try makeVault()
        let log = AuthFailureLog(vault: vault)
        let t0 = 1_700_000_000
        for _ in 0..<50 { log.record(actor: "http:tcp", reason: "TCP 401：bearer 不匹配", now: t0) }
        var rows = try authFails(vault)
        XCTAssertEqual(rows.count, 1, "同一个 60 秒窗口里 50 次失败只该留一行")
        XCTAssertFalse(rows[0].detail!.contains("合并"), "第一条没有可合并的历史")

        log.record(actor: "http:tcp", reason: "TCP 401：bearer 不匹配", now: t0 + AuthFailureLog.cooldown)
        rows = try authFails(vault)
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows[0].detail!.contains("49"), rows[0].detail!)
        XCTAssertTrue(rows[0].detail!.contains("合并"), rows[0].detail!)
    }

    /// 换一种失败不合并：三种原因的频率各自都有意义（缺 header 与拿错 token 是两回事）
    func testDifferentReasonsAreNotMergedIntoEachOther() throws {
        let vault = try makeVault()
        let log = AuthFailureLog(vault: vault)
        let t0 = 1_700_000_000
        log.record(actor: "http:tcp", reason: "A", now: t0)
        log.record(actor: "http:tcp", reason: "B", now: t0)
        log.record(actor: "http:tcp", reason: "A", now: t0)
        XCTAssertEqual(try authFails(vault).count, 3)
    }

    // MARK: - UDS 对端身份

    func testPeerRejectionDecisions() {
        XCTAssertNil(PeerCredentials.rejection(getuid()), "本机自己的连接必须放行")
        XCTAssertTrue(PeerCredentials.rejection(nil)!.contains("getpeereid"))
        let other: uid_t = getuid() == 0 ? 1 : 0
        XCTAssertTrue(PeerCredentials.rejection(other)!.contains("不一致"))
    }

    /// 真的走一遍 `getpeereid`：这条挂了就等于把整个 UDS 面锁死（拒绝是默认方向）
    func testPeerUIDOnARealSocketPairIsThisUser() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[0]); close(fds[1]) }
        XCTAssertEqual(PeerCredentials.peerUID(fds[0]), getuid())
        XCTAssertNil(PeerCredentials.rejection(PeerCredentials.peerUID(fds[0])))
    }

    /// fd 不是 unix stream socket 时读不到对端 ⇒ 拒绝，而不是"算了放过"
    func testPeerUIDOnANonSocketFailsClosed() throws {
        let path = NSTemporaryDirectory() + "keyland-not-a-socket-\(UUID().uuidString)"
        FileManager.default.createFile(atPath: path, contents: Data())
        defer { try? FileManager.default.removeItem(atPath: path) }
        let fd = open(path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertTrue(PeerCredentials.rejection(PeerCredentials.peerUID(fd))!.contains("getpeereid"))
    }
}
