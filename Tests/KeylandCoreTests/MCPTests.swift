import XCTest
import Foundation
@testable import KeylandCore

/// MCP 那层真正要守住的不是 JSON 形状，是两条边界：**明文出口默认关着**、**除协议内容外什么都不往
/// 响应里放**（值、bearer 都不行）。协议细节（版本号、-32601 这些）也有测试，因为它们错了客户端
/// 直接连不上，但那是能立刻发现的错；把凭据送进模型上下文是发现不了的错。
final class MCPTests: XCTestCase {
    private var dirs: [URL] = []
    private let kekBytes = Data((0..<32).map { UInt8($0 &+ 11) })
    private let secret = "MCP-PLAIN-6d2c1f4a-must-not-leave-the-machine"

    private func makeVault() throws -> Vault {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keyland-mcp-\(UUID().uuidString)")
        dirs.append(dir)
        return try Vault(paths: VaultPaths(dir: dir), keys: StaticKEKProvider(kek: kekBytes))
    }

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
    }

    // MARK: - 小工具

    private func rpc(_ method: String, _ params: [String: JSONValue] = [:], id: JSONValue = .int(1)) -> String {
        String(decoding: JSONValue.object([
            "jsonrpc": .string("2.0"), "id": id, "method": .string(method),
            "params": .object(params),
        ]).serialized(), as: UTF8.self)
    }

    /// 发一条拿回响应对象；nil = 这轮不该有响应
    private func send(_ server: MCPServer, _ line: String) throws -> [String: JSONValue]? {
        guard let out = server.handle(line: line) else { return nil }
        guard case .object(let obj) = try JSON.parse(out) else {
            XCTFail("响应不是 JSON 对象：\(out)")
            return nil
        }
        // 每条响应都必须原样回显 id
        if case .int(let wanted)? = try JSON.parse(line).objectValue?["id"] {
            XCTAssertEqual(obj["id"]?.intValue, wanted, "id 没回显")
        }
        return obj
    }

    private func result(_ reply: [String: JSONValue]?) -> [String: JSONValue]? {
        reply?["result"]?.objectValue
    }

    private func errorCode(_ reply: [String: JSONValue]?) -> Int? { reply?["error"]?["code"]?.intValue }

    /// 一次工具调用的 (text, isError, structuredContent)
    private struct ToolReply {
        let text: String
        let isError: Bool
        let json: JSONValue?
        let raw: [String: JSONValue]
    }

    private func tool(_ server: MCPServer, _ name: String, _ args: [String: JSONValue] = [:]) throws -> ToolReply {
        guard let reply = try send(server, rpc("tools/call", ["name": .string(name),
                                                              "arguments": .object(args)])) else {
            return XCTFailContext("tools/call \(name) 没响应")
        }
        guard let res = result(reply) else {
            return XCTFailContext("tools/call \(name) 没有 result：\(String(describing: reply["error"]))")
        }
        var text = ""
        if case .array(let blocks)? = res["content"], case .string(let t)? = blocks.first?["text"] {
            text = t
        }
        return ToolReply(text: text, isError: res["isError"]?.boolValue ?? false,
                         json: res["structuredContent"], raw: reply)
    }

    private func XCTFailContext(_ message: String) -> ToolReply {
        XCTFail(message)
        return ToolReply(text: "", isError: true, json: nil, raw: [:])
    }

    private func seeded() throws -> (Vault, MCPServer) {
        let vault = try makeVault()
        try vault.addItem(slug: "default", kind: .token, name: "GITHUB_TOKEN", value: Data(secret.utf8),
                          hint: "ghu_AAAA…ZZZZ")
        try vault.addItem(slug: "default", kind: .sshKey, name: "id_ed25519", value: Data("ssh key body".utf8))
        return (vault, MCPServer(vault: vault))
    }

    // MARK: - 握手与发现

    func testLegacyInitializeHandshake() throws {
        let (vault, _) = try seeded()
        let server = MCPServer(vault: vault)
        let reply = try send(server, rpc("initialize", ["protocolVersion": .string("2024-11-05"),
                                                        "capabilities": .object([:]),
                                                        "clientInfo": .object(["name": .string("claude"),
                                                                               "version": .string("1.2")])]))
        let res = result(reply)
        XCTAssertEqual(reply?["jsonrpc"]?.stringValue, "2.0", "少了 jsonrpc")
        XCTAssertEqual(res?["protocolVersion"]?.stringValue, "2024-11-05", "要的版本没原样回显")
        XCTAssertNotNil(res?["capabilities"]?["tools"], "没声明 tools 能力")
        XCTAssertEqual(res?["serverInfo"]?["name"]?.stringValue, "keyland")
    }

    func testUnknownProtocolVersionRejectedNotIgnored() throws {
        let (_, server) = try seeded()
        // 2026-07-28 这一代：版本随每条请求的 _meta 走，认不了就明确拒绝，不许按另一代糊弄
        let rejected = try send(server, rpc("server/discover", [
            "clientInfo": .object(["name": .string("claude")]),
            "_meta": .object([MCPServer.metaVersion: .string("1999-01-01")]),
        ]))
        XCTAssertEqual(errorCode(rejected), -32022)
        let supported = rejected?["error"]?["data"]?["supported"]?.arrayValue ?? []
        XCTAssertTrue(supported.contains { $0.stringValue == MCPServer.protocolVersion },
                      "错误里得告诉客户端我们认哪些版本")
        let ok = try send(server, rpc("server/discover", [
            "_meta": .object([MCPServer.metaVersion: .string("2026-07-28")]),
        ]))
        XCTAssertEqual(result(ok)?["_meta"]?[MCPServer.metaVersion]?.stringValue, MCPServer.protocolVersion,
                       "谈定的版本要在结果的 _meta 里回显")
        // 老握手没有"拒绝"这一说：认不了就答我们自己支持的版本，让客户端决定还走不走
        let unknown = try send(server, rpc("initialize", ["protocolVersion": .string("1999-01-01")]))
        XCTAssertEqual(result(unknown)?["protocolVersion"]?.stringValue, MCPServer.protocolVersion)
        let known = try send(server, rpc("initialize", ["protocolVersion": .string("2024-11-05")]))
        XCTAssertEqual(result(known)?["protocolVersion"]?.stringValue, "2024-11-05",
                       "认得的版本要原样回显，客户端按这个决定后续行为")
    }

    func testEveryNotificationGetsNoReply() throws {
        let (_, server) = try seeded()
        for method in ["notifications/initialized", "notifications/cancelled", "notifications/progress",
                       "notifications/message", "notifications/roots/list_changed"] {
            let line = String(decoding: JSONValue.object([
                "jsonrpc": .string("2.0"), "method": .string(method),
            ]).serialized(), as: UTF8.self)
            XCTAssertNil(server.handle(line: line), "\(method) 是通知，回话就破坏流了")
        }
    }

    func testProtocolLevelErrors() throws {
        let (_, server) = try seeded()
        let garbage = server.handle(line: "{not json")
        XCTAssertEqual(try JSON.parse(garbage ?? "{}")["error"]?["code"]?.intValue, -32700)
        XCTAssertEqual(errorCode(try send(server, rpc("no/such/method"))), -32601)
        // 批量请求：现行规范不许再出现，没理由为它写代码
        XCTAssertEqual(errorCode(try send(server, "[{},{},{}]")), -32600)
        // 没有 method 的对象
        XCTAssertEqual(errorCode(try send(server, #"{"jsonrpc":"2.0","id":7}"#)), -32600)
        let blank = server.handle(line: "   ")
        XCTAssertNil(blank, "空行不该产生响应")
    }

    func testStringIdIsEchoedAsAString() throws {
        let (_, server) = try seeded()
        let reply = try send(server, rpc("tools/list", id: .string("req-7")))
        XCTAssertEqual(reply?["id"]?.stringValue, "req-7", "数字和字符串两种 id 都得原样回显")
    }

    // MARK: - 工具表

    func testToolListingIsCompleteAndDocumented() throws {
        let (_, server) = try seeded()
        let res = result(try send(server, rpc("tools/list")))
        let tools = res?["tools"]?.arrayValue ?? []
        XCTAssertEqual(tools.count, MCPServer.toolSpecs.count)
        for spec in MCPServer.toolSpecs {
            guard let found = tools.first(where: { $0["name"]?.stringValue == spec.name }) else {
                return XCTFail("tools/list 里没有 \(spec.name)")
            }
            XCTAssertNotNil(found["inputSchema"]?["properties"], "\(spec.name) 的 inputSchema 不像 schema")
            XCTAssertGreaterThan(found["description"]?.stringValue?.count ?? 0, 20,
                                 "\(spec.name) 的说明太短，模型照着它行动")
        }
        XCTAssertEqual(res?["resultType"]?.stringValue, "complete", "工具列表是一次性完整结果")
        XCTAssertEqual(res?["cacheScope"]?.stringValue, "private",
                       "条目名字是本机私有数据，别让客户端拿去共享缓存")
    }

    func testUnknownToolIsAProtocolErrorNotAToolFailure() throws {
        let (_, server) = try seeded()
        let reply = try send(server, rpc("tools/call", ["name": .string("vault_wipe")]))
        XCTAssertEqual(errorCode(reply), -32602, "方法名不认识属于协议错，不是工具失败")
    }

    // MARK: - 明文出口

    func testListGivesHintsNotValues() throws {
        let (_, server) = try seeded()
        let got = try tool(server, "item_list")
        XCTAssertFalse(got.isError)
        XCTAssertFalse(got.text.contains(secret), "item_list 把明文带出去了")
        XCTAssertFalse(MCPServer.encode(got.json ?? .null).contains(secret), "structuredContent 里也有明文")
        XCTAssertTrue(got.text.contains("GITHUB_TOKEN"))
        XCTAssertTrue(got.text.contains("ghu_AAAA…ZZZZ"), "提示字段该给，这是认条目的依据")
    }

    func testItemGetRefusedUntilTheUserTurnsItOn() throws {
        let (vault, server) = try seeded()
        let got = try tool(server, "item_get", ["name": .string("GITHUB_TOKEN")])
        XCTAssertTrue(got.isError, "默认必须拒绝")
        XCTAssertTrue(got.text.contains("--allow-reveal"), "得告诉用户怎么开")
        XCTAssertFalse(got.text.contains(secret))
        let audit = try vault.recentAudit(limit: 50)
        XCTAssertFalse(audit.contains { $0.action == AuditAction.reveal },
                       "没给明文就不该记成一次读取")

        let opened = MCPServer(vault: vault, allowReveal: true)
        _ = try send(opened, rpc("initialize", ["protocolVersion": .string("2024-11-05"),
                                                "clientInfo": .object(["name": .string("claude")])]))
        let got2 = try tool(opened, "item_get", ["name": .string("GITHUB_TOKEN")])
        XCTAssertFalse(got2.isError, "开了开关就该给")
        XCTAssertEqual(got2.text, secret)
        XCTAssertEqual(got2.json?["bytes"]?.intValue, secret.utf8.count)
        // 审计要能看出是"哪个客户端经 MCP 读的"
        let actor = try vault.recentAudit(limit: 10).first { $0.action == AuditAction.reveal }?.actor
        XCTAssertEqual(actor, "mcp:claude")
    }

    func testNonUTF8ValueComesBackAsBase64() throws {
        let vault = try makeVault()
        let raw = Data([0x00, 0xff, 0xfe, 0x41])
        try vault.addItem(slug: "default", kind: .secret, name: "blob", value: raw)
        let server = MCPServer(vault: vault, allowReveal: true)
        let got = try tool(server, "item_get", ["name": .string("blob")])
        XCTAssertEqual(got.json?["encoding"]?.stringValue, "base64")
        XCTAssertEqual(got.json?["value_base64"]?.stringValue, raw.base64EncodedString())
    }

    // MARK: - 写入侧

    func testAddRefusesShapeMismatchUntilForced() throws {
        let (vault, server) = try seeded()
        let bad = try tool(server, "item_add", ["name": .string("GH"), "format": .string("github-pat"),
                                                "value": .string("ghu_pasted_from_a_screenshot")])
        XCTAssertTrue(bad.isError)
        XCTAssertTrue(bad.text.contains("force"), "要给出路：force")
        let good = try tool(server, "item_add", ["name": .string("GH"), "format": .string("github-pat"),
                                                 "value": .string("ghu_16CharsExampleOK"), "force": .bool(true)])
        XCTAssertFalse(good.isError, good.text)
        XCTAssertNotNil(try vault.item(slug: "default", name: "GH"))
    }

    func testGeneratedValuesNeverComeBack() throws {
        let (vault, server) = try seeded()
        let got = try tool(server, "token_generate", ["format": .string("hex32"), "name": .string("webhook_secret")])
        XCTAssertFalse(got.isError, got.text)
        let item = try XCTUnwrap(try vault.item(slug: "default", name: "webhook_secret"))
        let stored = String(decoding: try vault.plaintext(of: item), as: UTF8.self)
        XCTAssertEqual(stored.count, 64)
        XCTAssertFalse(MCPServer.encode(.object(got.raw)).contains(stored), "生成的值不能从 MCP 出去")
        XCTAssertTrue(got.text.contains("keyland get webhook_secret"), "该指回本机 CLI")
    }

    func testAddFromFileReadsDiskNotTheConversation() throws {
        let vault = try makeVault()
        let server = MCPServer(vault: vault)
        let path = NSTemporaryDirectory() + "keyland-mcp-key-\(UUID().uuidString)"
        try Data(secret.utf8).write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        let got = try tool(server, "item_add", ["name": .string("from_file"),
                                                "value_from_file": .string(path)])
        XCTAssertFalse(got.isError, got.text)
        XCTAssertFalse(MCPServer.encode(.object(got.raw)).contains(secret), "存进去就算了，别回显")
        let missing = try tool(server, "item_add", ["name": .string("nope"),
                                                    "value_from_file": .string(path + "-x")])
        XCTAssertTrue(missing.isError)
    }

    func testRotateRefusesThingsWeCannotMake() throws {
        let (_, server) = try seeded()
        let got = try tool(server, "item_rotate", ["name": .string("GITHUB_TOKEN")])
        XCTAssertTrue(got.isError, "ghu_ 是 GitHub 签发的，本地造不出合法的")
        XCTAssertFalse(got.text.contains(secret))
    }

    func testRemoveTellsYouTheHistoryWentToo() throws {
        let (vault, server) = try seeded()
        let got = try tool(server, "item_remove", ["name": .string("id_ed25519")])
        XCTAssertFalse(got.isError, got.text)
        XCTAssertTrue(got.text.contains("历史"), "删了要讲清楚连历史一起没了")
        XCTAssertNil(try vault.item(slug: "default", name: "id_ed25519", kind: .sshKey))
    }

    func testSetExpiryRoundTrip() throws {
        let (vault, server) = try seeded()
        let got = try tool(server, "item_set_expiry", ["name": .string("GITHUB_TOKEN"),
                                                       "expires": .string("2099-01-31")])
        XCTAssertFalse(got.isError, got.text)
        let item = try XCTUnwrap(try vault.item(slug: "default", name: "GITHUB_TOKEN"))
        XCTAssertEqual(item.expiresAt, Util.parseLocalDate("2099-01-31"))
        let cleared = try tool(server, "item_set_expiry", ["name": .string("GITHUB_TOKEN")])
        XCTAssertFalse(cleared.isError)
        XCTAssertNil(try vault.item(slug: "default", name: "GITHUB_TOKEN")?.expiresAt)
        let bogus = try tool(server, "item_set_expiry", ["name": .string("GITHUB_TOKEN"),
                                                         "expires": .string("31/01/2099")])
        XCTAssertTrue(bogus.isError)
    }

    func testMissingArgumentsSayWhichOne() throws {
        let (_, server) = try seeded()
        let got = try tool(server, "item_add", ["value": .string("x")])
        XCTAssertTrue(got.isError)
        XCTAssertTrue(got.text.contains("name"), "错误里要点名缺的是哪个参数")
    }

    func testProjectCreateIsIdempotent() throws {
        let (vault, server) = try seeded()
        _ = try tool(server, "project_create", ["slug": .string("home"), "name": .string("家里")])
        let again = try tool(server, "project_create", ["slug": .string("home")])
        XCTAssertFalse(again.isError, "已存在就算成功")
        XCTAssertEqual(try vault.allProjects().filter { $0.slug == "home" }.count, 1)
    }

    func testAuditTailNeverCarriesValues() throws {
        let vault = try makeVault()
        try vault.addItem(slug: "default", kind: .token, name: "T", value: Data(secret.utf8), hint: "abcd…wxyz")
        let server = MCPServer(vault: vault, allowReveal: true)
        _ = try tool(server, "item_get", ["name": .string("T")])
        let got = try tool(server, "audit_tail", ["limit": .int(5)])
        XCTAssertFalse(got.isError)
        XCTAssertFalse(MCPServer.encode(got.json ?? .null).contains(secret), "审计表里不许有明文")
        XCTAssertTrue(got.text.contains(AuditAction.reveal))
    }

    func testAgentStatusWithoutAnAgent() throws {
        let (_, server) = try seeded()
        let got = try tool(server, "agent_status")
        XCTAssertFalse(got.isError, "没 agent 是常态，不是错误")
        XCTAssertEqual(got.json?["running"]?.boolValue, false)
    }

    func testVaultStatusCounts() throws {
        let (_, server) = try seeded()
        let got = try tool(server, "vault_status")
        XCTAssertFalse(got.isError)
        XCTAssertEqual(got.json?["items"]?.intValue, 2)
        XCTAssertEqual(got.json?["by_kind"]?["token"]?.intValue, 1)
    }
}
