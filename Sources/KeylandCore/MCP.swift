import Foundation
import Darwin

/// MCP（Model Context Protocol）服务：`keyland mcp` 用 stdio 当传输，一行一条 JSON-RPC 消息。
///
/// 为什么要这一层：CLI 的输出模型读得懂，但"每个动作 fork 一个进程再去解析中文表格"不是接口。
/// 更要紧的是**权限在这里才有地方落地** —— 值一旦进了模型上下文，就可能跟着提示送进远端 API，
/// 那是这台机器之外的边界。所以唯一的明文出口 `item_get` 默认是关的，必须
/// `keyland mcp --allow-reveal`；其余工具只碰指纹、字节数与元数据。
///
/// 版本：现行规范 2026-07-28 靠每条请求 `_meta` 里的 protocolVersion 协商，`server/discover`
/// 是必须实现的发现方法；2025-11-25 及更早的客户端还要 `initialize` 握手。两代都接 ——
/// 我们的行为在两代之间没有区别，把旧客户端挡在门外只会让它连不上，不会更安全的。
/// 认不出的版本回 -32022（附我们支持的版本），不装懂。
///
/// stdio 的硬规矩（规范里写的是 MUST NOT）：**stdout 上只许出现 MCP 消息**，日志一律走 stderr。
/// 所以 `run` 先关掉 stdout 的缓冲，并且除了返回值之外一句都不往 stdout 打。
/// 一个 stdio 会话一个实例（客户端 fork 出来的那条管道就是一段会话），所以要是有状态可改
/// （客户端自报的名字），它是 class 而不是 struct。
public final class MCPServer {
    public static let protocolVersion = "2026-07-28"
    public static let supportedVersions = [protocolVersion]
    /// 握手那一代的版本号：带这些之一的请求照旧应答（行为一致，没必要拒）
    static let legacyVersions: Set<String> = ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"]
    public static let serverName = "keyland"
    public static let serverVersion = AgentRouter.version

    /// `_meta` 里那几个键是规范定的全名
    static let metaVersion = "io.modelcontextprotocol/protocolVersion"
    static let metaServerInfo = "io.modelcontextprotocol/serverInfo"

    /// 工具自己出了问题（找不到条目、参数不对、没开明文）走 `isError`，
    /// 不走 JSON-RPC 错误 —— 规范说这样模型才看得见、才能自己纠正
    struct ToolError: Error { let message: String }

    public let vault: Vault
    /// 明文出口开关。默认关：值进了模型上下文就收不回来。
    public let allowReveal: Bool
    /// 客户端在 initialize / server/discover 里报的名字，用来把审计写成 `mcp:claude` 这样 ——
    /// 同一台机器上 Claude 和 Cursor 读了同一条凭据，事后得能分清是谁干的。
    var clientInfo = ""
    var auditActor: String { clientInfo.isEmpty ? "mcp" : "mcp:\(clientInfo)" }

    public init(vault: Vault, allowReveal: Bool = false) {
        self.vault = vault
        self.allowReveal = allowReveal
    }

    // MARK: - 一行进一行出

    /// 处理一行。返回 nil = 不该回话（通知、或空行）。返回值**不含**换行。
    public func handle(line: String) -> String? {
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        guard let value = try? JSON.parse(text) else {
            return Self.encode(Self.error(id: nil, code: -32700, message: "这一行不是合法 JSON"))
        }
        guard let response = respond(value) else { return nil }
        return Self.encode(response)
    }

    /// stderr 是 MCP 唯一允许的日志去处（stdout 上只许有协议消息）
    public static func log(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    /// stdio 循环：EOF（客户端关掉输入流）就干净退出 —— 规范说这是主要的优雅关闭信号。
    public func run(onNote: ((String) -> Void)? = nil) {
        let note = onNote ?? Self.log
        setvbuf(stdout, nil, _IOLBF, 0)
        note("keyland mcp：等 stdin 的 JSON-RPC（明文出口\(allowReveal ? "已开" : "没开，item_get 会拒绝")）")
        // 一行一条：stdin 到 EOF 就是客户端关流，正常收尾
        while let line = readLine() {
            guard let reply = handle(line: line) else { continue }
            FileHandle.standardOutput.write(Data(reply.utf8))
            FileHandle.standardOutput.write(Data([0x0A]))
        }
        note("stdin 关了就收摊")
    }

    // MARK: - 分派

    /// 一条消息进，应答（或 nil）出。单独拎出来是为了不用起进程就能测协议。
    func respond(_ message: JSONValue) -> JSONValue? {
        guard let obj = message.objectValue, let method = obj["method"]?.stringValue else {
            return Self.error(id: message.objectValue?["id"], code: -32600,
                              message: "不是一条 JSON-RPC 请求（缺 method）")
        }
        let id = obj["id"]
        let isRequest = id != nil
        let params = obj["params"]?.objectValue ?? [:]

        // 通知不回话（规范的 JSONRPCNotification 没有 id）
        if !isRequest { return nil }

        // 客户端自报的身份留着写审计（后续每条请求也可能带，见到就更新）
        if let name = params["clientInfo"]?["name"]?.stringValue, !name.isEmpty {
            clientInfo = name
        }

        // 版本协商：带了却不认识就直接说，别按另一代的语义糊弄过去
        if let requested = params["_meta"]?[Self.metaVersion]?.stringValue,
           !Self.supportedVersions.contains(requested), !Self.legacyVersions.contains(requested) {
            return Self.error(id: id, code: -32022, message: "不支持的 protocolVersion：\(requested)",
                              data: .object(["supported": .array(Self.supportedVersions.map { .string($0) }),
                                             "requested": .string(requested)]))
        }

        switch method {
        case "server/discover":
            // 谈定的版本按规范回显在结果的 _meta 里：客户端拿它决定后续请求怎么发
            return Self.result(id, Self.discover(negotiated: params["_meta"]?[Self.metaVersion]?.stringValue
                                                     ?? Self.protocolVersion))
        case "initialize":
            // 老握手：客户端要哪代就给哪代（我们两代行为一致）
            let asked = params["protocolVersion"]?.stringValue ?? Self.protocolVersion
            return Self.result(id, .object([
                "protocolVersion": .string(Self.legacyVersions.contains(asked) ? asked : Self.protocolVersion),
                "capabilities": .object(["tools": .object([:])]),
                "serverInfo": .object(["name": .string(Self.serverName), "version": .string(Self.serverVersion)]),
                "instructions": .string(instructions),
            ]))
        case "ping":
            return Self.result(id, .object(["resultType": .string("complete")]))
        case "tools/list":
            return Self.result(id, .object([
                "resultType": .string("complete"),
                "tools": .array(Self.toolSpecs.map { spec in
                    .object(["name": .string(spec.name), "title": .string(spec.title),
                             "description": .string(spec.description), "inputSchema": spec.schema])
                }),
                "ttlMs": .int(3_600_000),
                // 条目名字与指纹是本机私有数据，别让客户端拿去共享缓存
                "cacheScope": .string("private"),
            ]))
        case "tools/call":
            guard let name = params["name"]?.stringValue else {
                return Self.error(id: id, code: -32602, message: "tools/call 缺 name")
            }
            guard Self.toolSpecs.contains(where: { $0.name == name }) else {
                return Self.error(id: id, code: -32602, message: "没有这个工具：\(name)")
            }
            let args = params["arguments"]?.objectValue ?? [:]
            let payload: JSONValue
            do {
                let done = try call(name, args)
                payload = .object([
                    "resultType": .string("complete"),
                    "content": .array([.object(["type": .string("text"), "text": .string(done.text)])]),
                    "structuredContent": done.json,
                    "isError": .bool(false),
                ])
            } catch let e as ToolError {
                payload = Self.toolFailure(e.message)
            } catch let e as KeylandError {
                payload = Self.toolFailure(e.message)
            } catch {
                payload = Self.toolFailure("\(error)")
            }
            return Self.result(id, payload)
        default:
            return Self.error(id: id, code: -32601, message: "没实现的方法：\(method)")
        }
    }

    static func discover(negotiated: String) -> JSONValue {
        .object([
            "resultType": .string("complete"),
            // 我们认的版本都列出来，客户端挑一个用于后续请求
            "supportedVersions": .array(supportedVersions.map { .string($0) }),
            "capabilities": .object(["tools": .object([:])]),
            "_meta": .object([
                metaVersion: .string(negotiated),
                metaServerInfo: .object(["name": .string(serverName), "version": .string(serverVersion)]),
            ]),
            "ttlMs": .int(3_600_000),
            // 条目名字与指纹是本机私有数据，别让客户端拿去共享缓存
            "cacheScope": .string("private"),
        ])
    }

    /// 写给客户端塞进系统提示的那段话：说明白的边界比让人猜要省事
    var instructions: String {
        "keyland 是本机的 SSH 私钥 / token 保险库（数据在 SQLite，主密钥在 macOS 钥匙串）。"
        + "默认情况下没有任何工具能读到明文值，只有指纹与字节数；"
        + (allowReveal
           ? "本进程用 --allow-reveal 启动，item_get 会返回明文 —— 值一旦贴进对话就可能随提示送出这台机器，只在用户明确要求时取。"
           : "item_get 会拒绝：要明文得让本机用户重跑 keyland mcp --allow-reveal。")
        + " 删条目（item_remove）会把轮换历史一起删掉，先跟用户确认。"
    }

    // MARK: - 外壳小工具

    private static func result(_ id: JSONValue?, _ result: JSONValue) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id ?? .null, "result": result])
    }

    static func error(id: JSONValue?, code: Int, message: String, data: JSONValue? = nil) -> JSONValue {
        var err: [String: JSONValue] = ["code": .int(code), "message": .string(message)]
        if let data { err["data"] = data }
        return .object(["jsonrpc": .string("2.0"), "id": id ?? .null, "error": .object(err)])
    }

    static func toolFailure(_ message: String) -> JSONValue {
        .object([
            "resultType": .string("complete"),
            "content": .array([.object(["type": .string("text"), "text": .string(message)])]),
            "isError": .bool(true),
        ])
    }

    static func encode(_ value: JSONValue) -> String { String(decoding: value.serialized(), as: UTF8.self) }
}
