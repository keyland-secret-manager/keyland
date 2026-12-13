import Foundation

/// MCP 的工具表与实现。规则只有两条，都是"模型会照这句话行动"逼出来的：
///
/// 1. **只有 `item_get` 碰明文**，而且默认关掉（`keyland mcp --allow-reveal` 才开）。其余工具给的是
///    指纹（`头8…尾4`）、字节数、版本号、时间 —— 够模型判断"是哪一条"，不够把凭据带走。
/// 2. 工具自己出问题（找不到条目、参数不对、明文没开）一律走 `isError` + 一句能照着改的话，
///    **不**报 JSON-RPC 错误：规范要求这样模型才看得见、才可能自己纠正。
extension MCPServer {
    struct ToolSpec {
        let name: String
        let title: String
        let description: String
        let schema: JSONValue
    }

    static func objectSchema(_ properties: [String: JSONValue], _ required: [String] = []) -> JSONValue {
        .object([
            "type": .string("object"),
            "properties": .object(properties),
            "additionalProperties": .bool(false),
            "required": .array(required.map { .string($0) }),
        ])
    }

    private static let nameProp: JSONValue = .object(["type": .string("string"),
        "description": .string("条目名")])
    private static let projectProp: JSONValue = .object(["type": .string("string"),
        "description": .string("项目 slug，省略就是 default")])
    private static let envProp: JSONValue = .object(["type": .string("string"),
        "description": .string("环境名，省略就是 dev")])
    private static let kindProp: JSONValue = .object(["type": .string("string"),
        "enum": .array(["token", "ssh_key", "secret"].map { .string($0) }),
        "description": .string("条目类型；同名不同 kind 是两条不同的条目")])

    /// 加新工具：这里加一条，`call` 里加一个 case。描述是给模型看的说明书，写清楚边界。
    static let toolSpecs: [ToolSpec] = [
        ToolSpec(
            name: "vault_status", title: "库的概况",
            description: "数据目录、主密钥来源、条目数、有没有 agent 在跑。想先确认 keyland 可用就调这个。不返回任何值。",
            schema: objectSchema([:])),
        ToolSpec(
            name: "agent_status", title: "常驻 agent 状态",
            description: "agent 在不在跑、Infisical 兼容面的地址。不含 bearer（那是凭据，本机用 keyland token 取）。",
            schema: objectSchema([:])),
        ToolSpec(
            name: "project_list", title: "列项目",
            description: "所有项目的 slug / 名字 / id。项目只是命名空间，不是安全边界。",
            schema: objectSchema([:])),
        ToolSpec(
            name: "project_create", title: "建项目",
            description: "建一个项目（slug 已存在就原样返回，幂等）。slug 是 1-32 位小写字母/数字/_/-。",
            schema: objectSchema([
                "slug": .object(["type": .string("string"), "description": .string("项目 slug")]),
                "name": .object(["type": .string("string"), "description": .string("显示名，省略就用 slug")]),
            ], ["slug"])),
        ToolSpec(
            name: "item_list", title: "列条目",
            description: """
            按项目 / 环境 / kind 过滤列条目。给的是提示字段（头 8 位…尾 4 位）、字节数、版本、到期状态 —— 不解密。
            认条目靠这个，别靠 item_get 去挨个试。
            """,
            schema: objectSchema(["project": projectProp, "env": envProp, "kind": kindProp])),
        ToolSpec(
            name: "item_get", title: "取一条的值（明文，默认关）",
            description: """
            返回一条的明文值。**默认禁用**：值进了对话就可能随提示送出这台机器，所以只有本机用户
            用 `keyland mcp --allow-reveal` 重启这个服务才可用，否则本工具回一句拒绝。
            判断"是不是这一条"用 item_list 的指纹就够，不要用本工具去试。每次成功调用都写审计（actor=mcp）。
            """,
            schema: objectSchema(["name": nameProp, "project": projectProp, "env": envProp, "kind": kindProp],
                                 ["name"])),
        ToolSpec(
            name: "item_add", title: "存一条",
            description: """
            存新条目（同名同环境同 kind 已存在就报错，不覆盖 —— 换值用 item_rotate）。
            值三选一：`value`（字符串）、`value_from_file`（读本机路径，适合私钥）、`format`（本地能造的种类现造一条）。
            现造的那条**不返回明文**，只告诉你存好了；要给人用就让他 `keyland get NAME`。
            kind=ssh_key 会当场解析私钥并自动记 SHA256 指纹；`format` 顺带校验形状（粘贴截断当场报错，`force` 才放行）。
            """,
            schema: objectSchema([
                "name": nameProp,
                "value": .object(["type": .string("string"), "description": .string("值本身（会进对话，能不填就别填）")]),
                "value_from_file": .object(["type": .string("string"),
                                            "description": .string("从本机文件读值；比把值贴进参数干净")]),
                "format": .object(["type": .string("string"),
                                   "description": .string("token 种类 id（token_formats 看有哪些）：有值时校验形状，没值时现造一条")]),
                "kind": kindProp,
                "project": projectProp, "env": envProp,
                "expires": .object(["type": .string("string"),
                                    "description": .string("到期日 YYYY-MM-DD（按本机时区零点）")]),
                "hint": .object(["type": .string("string"), "description": .string("提示字段；省略就按形状/指纹自动填")]),
                "force": .object(["type": .string("boolean"),
                                  "description": .string("形状对不上也要存（用户确认过这条就是要存的）")]),
            ], ["name"])),
        ToolSpec(
            name: "item_remove", title: "删一条（连历史一起删）",
            description: "删条目。**轮换历史会一起删掉**，删了就回不来；动手前先跟用户确认，删完看 audit_tail。",
            schema: objectSchema(["name": nameProp, "project": projectProp, "env": envProp, "kind": kindProp],
                                 ["name"])),
        ToolSpec(
            name: "item_rotate", title: "换一条新的盖上",
            description: """
            只限本地能造的那几类（hex32 / github-webhook / base64url32 / base62-40）：现造一条新的盖上，
            旧值进 item_history。GitHub PAT、AWS、Stripe、JWT 那几种会拒绝并说明该去谁那儿要新的。
            不返回明文。新值还得在用它的那边也换掉 —— 旧值在那边并没失效。
            """,
            schema: objectSchema(["name": nameProp, "project": projectProp, "env": envProp,
                                  "format": .object(["type": .string("string"),
                                                     "description": .string("认不出这条是哪种时指定")])],
                                 ["name"])),
        ToolSpec(
            name: "item_history", title: "这一条的轮换历史",
            description: "被换下来过哪些版本（版本、时间、原因）。旧值取不出来，也不在这里返回。",
            schema: objectSchema(["name": nameProp, "project": projectProp, "env": envProp], ["name"])),
        ToolSpec(
            name: "item_set_expiry", title: "改到期时间",
            description: """
            改到期日（YYYY-MM-DD，本机时区零点），`expires` 省略或 null = 不再过期。
            不产生新版本、不动值；到期提醒会按新时间重新发一遍（还剩 7 天 / 1 天 / 已过期 各一次）。
            """,
            schema: objectSchema(["name": nameProp, "project": projectProp, "env": envProp,
                                  "expires": .object(["type": .string("string"),
                                                      "description": .string("YYYY-MM-DD；要清掉就别给")])],
                                 ["name"])),
        ToolSpec(
            name: "token_formats", title: "token 种类表",
            description: "有哪些种类、谁能造、干什么用。「本地可生成」的才能 item_add 现造 / item_rotate；「××才能签发」的只校验形状。",
            schema: objectSchema([:])),
        ToolSpec(
            name: "token_generate", title: "现造一条 token",
            description: """
            按种类生成并**存进库里**（`store` 为真时），值不返回 —— 明文不该经过这个进程出去。
            store=false 时只返回形状信息，不返回造出来的串（想给用户看就让他本机 keyland gen）。
            provider 那几类会拒绝。
            """,
            schema: objectSchema([
                "format": .object(["type": .string("string"), "description": .string("种类 id")]),
                "name": .object(["type": .string("string"), "description": .string("存进库时的条目名（store 时必填）")]),
                "project": projectProp, "env": envProp,
                "expires": .object(["type": .string("string"), "description": .string("到期日 YYYY-MM-DD")]),
            ], ["format"])),
        ToolSpec(
            name: "audit_tail", title: "最近的审计",
            description: "最近 N 条审计（默认 30）。只有动作、项目、条目名、指纹/字节数这类信息，永远没有明文值。",
            schema: objectSchema(["limit": .object(["type": .string("integer"),
                                                    "description": .string("1-500，默认 30")])])),
    ]

    // MARK: - 调用

    func call(_ name: String, _ args: [String: JSONValue]) throws -> (text: String, json: JSONValue) {
        switch name {
        case "vault_status": return try status()
        case "agent_status": return try agentStatus()
        case "project_list": return try projectList()
        case "project_create": return try projectCreate(args)
        case "item_list": return try itemList(args)
        case "item_get": return try itemGet(args)
        case "item_add": return try itemAdd(args)
        case "item_remove": return try itemRemove(args)
        case "item_rotate": return try itemRotate(args)
        case "item_history": return try itemHistory(args)
        case "item_set_expiry": return try itemSetExpiry(args)
        case "token_formats": return tokenFormats()
        case "token_generate": return try tokenGenerate(args)
        case "audit_tail": return try auditTail(args)
        default: throw ToolError(message: "没有这个工具：\(name)")
        }
    }

    // MARK: - 参数小工具

    private func stringArg(_ args: [String: JSONValue], _ key: String) -> String? {
        guard let v = args[key]?.stringValue, !v.isEmpty else { return nil }
        return v
    }

    private func requiredArg(_ args: [String: JSONValue], _ key: String) throws -> String {
        guard let v = stringArg(args, key) else { throw ToolError(message: "缺参数「\(key)」") }
        return v
    }

    private func kindArg(_ args: [String: JSONValue]) throws -> ItemKind? {
        guard let raw = stringArg(args, "kind") else { return nil }
        guard let kind = ItemKind(rawValue: raw) else {
            throw ToolError(message: "kind 只能是 \(ItemKind.allCases.map { $0.rawValue }.joined(separator: "/"))，给的是「\(raw)」")
        }
        return kind
    }

    /// 找条目：找不到就把话说清楚（同名不同环境要 env、不同 kind 要 kind，这条经验从 CLI 照搬）
    private func findItem(_ args: [String: JSONValue]) throws -> Item {
        let name = try requiredArg(args, "name")
        let slug = stringArg(args, "project") ?? "default"
        let kind = try kindArg(args)
        let found: Item?
        do {
            found = try vault.item(slug: slug, name: name, kind: kind, environment: stringArg(args, "env"))
        } catch let e as KeylandError {
            throw ToolError(message: e.message)
        }
        guard let found else {
            throw ToolError(message: "\(slug) 里没有 \(name)"
                + "（item_list 看全列表；同名不同环境用 env 指定，同名不同 kind 用 kind 指定）")
        }
        return found
    }

    private func expiryArg(_ args: [String: JSONValue]) throws -> Int? {
        guard let raw = stringArg(args, "expires") else { return nil }
        guard let ts = Util.parseLocalDate(raw) else {
            throw ToolError(message: "expires 要 YYYY-MM-DD，例 2027-01-31，给的是「\(raw)」")
        }
        return ts
    }

    private func formatArg(_ args: [String: JSONValue]) throws -> TokenFormat? {
        guard let raw = stringArg(args, "format") else { return nil }
        guard let found = Tokens.find(raw) else {
            throw ToolError(message: "token 种类不认识：\(raw)（token_formats 看有哪些）")
        }
        return found
    }

    /// 一行条目摘要：指纹而不是值
    private func describe(_ item: Item) -> String {
        var line = "\(item.kind.rawValue) \(item.projectSlug)/\(item.environment) \(item.name) "
            + "v\(item.version) \(item.valueByteCount)B"
        if let hint = item.publicHint { line += " \(hint)" }
        line += " \(Expiry.describe(item.expiresAt, now: Util.now()))"
        return line
    }

    private func itemJSON(_ item: Item) -> JSONValue {
        .object([
            "kind": .string(item.kind.rawValue), "project": .string(item.projectSlug),
            "environment": .string(item.environment), "name": .string(item.name),
            "version": .int(item.version), "bytes": .int(item.valueByteCount),
            "hint": item.publicHint.map { JSONValue.string($0) } ?? .null,
            "expires_at": item.expiresAt.map { JSONValue.int($0) } ?? .null,
            "expiry": .string(Expiry.describe(item.expiresAt, now: Util.now())),
            "created_at": .string(Util.stamp(item.createdAt)),
            "updated_at": .string(Util.stamp(item.updatedAt)),
        ])
    }

    // MARK: - 工具实现

    private func status() throws -> (String, JSONValue) {
        let counts = try vault.countsByKind()
        let byKind = Dictionary(uniqueKeysWithValues: counts.map { ($0.kind, $0.count) })
        let lines = [
            "数据目录 \(vault.paths.dir.path)",
            "主密钥 \(vault.kekSource)",
            "install id \(vault.installId ?? "（没有）")",
            "条目 \(try vault.itemCount()) 条" + (counts.isEmpty ? "" :
                "（" + counts.map { "\($0.kind) \($0.count)" }.joined(separator: "、") + "）"),
            "项目 \(try vault.allProjects().count) 个",
        ]
        return (lines.joined(separator: "\n"),
                .object(["data_dir": .string(vault.paths.dir.path), "kek": .string(vault.kekSource),
                         "install_id": vault.installId.map { JSONValue.string($0) } ?? .null,
                         "items": .int(try vault.itemCount()),
                         "by_kind": .object(byKind.mapValues { JSONValue.int($0) }),
                         "projects": .int(try vault.allProjects().count)]))
    }

    private func agentStatus() throws -> (String, JSONValue) {
        guard let port = try vault.agentPort() else {
            return ("agent 没在跑：本机跑 keyland serve，或 keyland agent install 开机自启",
                    .object(["running": .bool(false)]))
        }
        let alive = AgentService.probeTCP(port: port)
        let text = alive ? "agent 在跑：\(AgentService.loopbackURL(port: port))（bearer 用 keyland token 取）"
            : "port 文件说该在 127.0.0.1:\(port)，但连不上 —— agent 掉了，重跑 keyland serve"
        return (text, .object(["running": .bool(alive), "port": .int(Int(port)),
                              "url": alive ? .string(AgentService.loopbackURL(port: port)) : .null]))
    }

    private func projectList() throws -> (String, JSONValue) {
        let projects = try vault.allProjects()
        let lines = ["SLUG\tNAME\tID"] + projects.map { "\($0.slug)\t\($0.name)\t\($0.id)" }
        return (lines.joined(separator: "\n"),
                .array(projects.map { .object(["slug": .string($0.slug), "name": .string($0.name),
                                               "id": .string($0.id)]) }))
    }

    private func projectCreate(_ args: [String: JSONValue]) throws -> (String, JSONValue) {
        let p = try vault.ensureProject(slug: try requiredArg(args, "slug"), name: stringArg(args, "name"))
        return ("项目 \(p.slug)（\(p.name)）已就绪",
                .object(["slug": .string(p.slug), "name": .string(p.name), "id": .string(p.id)]))
    }

    private func itemList(_ args: [String: JSONValue]) throws -> (String, JSONValue) {
        let items = try vault.items(slug: stringArg(args, "project"), kind: try kindArg(args),
                                    environment: stringArg(args, "env"))
        if items.isEmpty {
            return ("没有匹配的条目（item_list 不带参数就是全库）", .array([]))
        }
        let lines = items.map { describe($0) }
        return (lines.joined(separator: "\n"), .array(items.map { itemJSON($0) }))
    }

    private func itemGet(_ args: [String: JSONValue]) throws -> (String, JSONValue) {
        guard allowReveal else {
            throw ToolError(message: "item_get 没开：值进了对话就可能随提示送出这台机器，所以默认关。"
                + "要明文请让本机用户重跑 keyland mcp --allow-reveal；只是认条目的话 item_list 的指纹就够。")
        }
        let item = try findItem(args)
        let data = try vault.reveal(item: item, actor: auditActor)
        guard let text = String(bytes: data, encoding: .utf8) else {
            let b64 = data.base64EncodedString()
            return ("这条不是 UTF-8 文本（\(data.count) B），给的是 base64：\n\(b64)",
                    .object(["name": .string(item.name), "encoding": .string("base64"),
                             "bytes": .int(data.count), "value_base64": .string(b64)]))
        }
        return (text, .object(["name": .string(item.name), "encoding": .string("utf8"),
                               "bytes": .int(data.count), "value": .string(text)]))
    }

    private func itemAdd(_ args: [String: JSONValue]) throws -> (String, JSONValue) {
        let name = try requiredArg(args, "name")
        let kind = try kindArg(args) ?? .token
        let format = try formatArg(args)
        let environment = stringArg(args, "env") ?? Environment.default
        let project = stringArg(args, "project") ?? "default"
        let expires = try expiryArg(args)
        var hint = stringArg(args, "hint")
        var notes: [String] = []

        let value: Data
        var generated = false
        if let inline = args["value"]?.stringValue {
            value = Data(inline.utf8)
        } else if let path = stringArg(args, "value_from_file") {
            guard let data = FileManager.default.contents(atPath: path) else {
                throw ToolError(message: "读不到 value_from_file：\(path)")
            }
            value = data
        } else if let f = format, f.make != nil {
            value = Data(try Tokens.generate(as: f.id).utf8)
            generated = true
            notes.append("值是现造的，没返回给你（明文不该经过这条路出去）：本机 keyland get \(name) 取")
        } else if let f = format {
            throw ToolError(message: "\(f.label) 是\(f.issuer.label)，本地造不出来。"
                + "把现成的那条用 value 或 value_from_file 传进来。")
        } else {
            throw ToolError(message: "得给值：value、value_from_file，或者一个本地能造的 format")
        }
        guard !value.isEmpty else { throw ToolError(message: "值为空（避免误存，空值直接拒）") }

        let text: String? = String(bytes: value, encoding: .utf8)
        if kind == .sshKey {
            let parsed: ParsedSSHKey
            do { parsed = try SSHKey.parsePrivate(value) }
            catch let e as KeylandError { throw ToolError(message: e.message) }
            catch { throw ToolError(message: "私钥解析失败：\(error)") }
            if parsed.format == .pem { notes.append("老式 PEM 私钥，离线推不出公钥指纹；存好之后用 keyland verify ssh --pub 对一下") }
            if parsed.isEncrypted {
                notes.append("这把自带口令（\(parsed.kdfName)/\(parsed.cipherName)），agent 默认不列给 ssh；要用得 keyland unlock \(name)")
            }
            if hint == nil { hint = parsed.fingerprint }
        } else if let f = format, let body = text, let problem = f.check(body) {
            guard args["force"]?.boolValue == true else {
                throw ToolError(message: "\(f.label) 形状对不上：\(problem)。确认这条就是要存的，就带 force=true 再来一次")
            }
            notes.append("形状对不上但你说 force 就照存：\(problem)")
        }
        if hint == nil, kind != .sshKey, let body = text, generated == false, let guess = Tokens.infer(body) {
            hint = guess.hint(body)
            notes.append("形状像是 \(guess.id)，提示字段填了 \(hint ?? "-")")
        }

        let item = try vault.addItem(slug: project, kind: kind, name: name, value: value, hint: hint,
                                     expiresAt: expires, environment: environment, actor: auditActor)
        var lines = ["已存 \(item.projectSlug)/\(item.environment)/\(item.kind.rawValue)/\(item.name) "
                     + "v\(item.version)（\(item.valueByteCount)B）"]
        lines.append(contentsOf: notes.map { "  " + $0 })
        return (lines.joined(separator: "\n"),
                .object(["item": itemJSON(item), "generated": .bool(generated),
                         "notes": .array(notes.map { .string($0) })]))
    }

    private func itemRemove(_ args: [String: JSONValue]) throws -> (String, JSONValue) {
        let item = try findItem(args)
        try vault.delete(item: item, actor: auditActor)
        return ("删了 \(item.projectSlug)/\(item.kind.rawValue)/\(item.name)（轮换历史一起删了）",
                .object(["removed": .string(item.name), "project": .string(item.projectSlug),
                         "kind": .string(item.kind.rawValue), "versions": .int(item.version)]))
    }

    private func itemRotate(_ args: [String: JSONValue]) throws -> (String, JSONValue) {
        let item = try findItem(args)
        let format: TokenFormat
        if let forced = try formatArg(args) {
            format = forced
        } else {
            let current = try vault.reveal(item: item, actor: auditActor)
            guard let body = String(bytes: current, encoding: .utf8), let guess = Tokens.infer(body) else {
                throw ToolError(message: "认不出这一条现在是哪种 token；用 format 指定（token_formats 看有哪些）")
            }
            format = guess
        }
        let next = try Tokens.generate(as: format.id)
        let updated = try vault.update(item: item, to: Data(next.utf8), reason: "轮换（\(format.id)）", actor: auditActor)
        let lines = [
            "\(item.name) v\(item.version) → v\(updated.version)：新值按 \(format.id) 的形状盖上去了",
            "  新值没返回给你：本机 keyland get \(item.name) 取",
            "  用它的那边（服务配置、webhook 设置…）也得换成新值 —— 旧值在那边并没失效",
        ]
        return (lines.joined(separator: "\n"),
                .object(["name": .string(item.name), "from_version": .int(item.version),
                         "to_version": .int(updated.version), "format": .string(format.id),
                         "hint": updated.publicHint.map { JSONValue.string($0) } ?? .null]))
    }

    private func itemHistory(_ args: [String: JSONValue]) throws -> (String, JSONValue) {
        let item = try findItem(args)
        let rows = try vault.history(itemId: item.id)
        if rows.isEmpty {
            return ("\(item.name) 没被换过：还是 v\(item.version)（\(Util.stamp(item.createdAt)) 存进来的）",
                    .array([]))
        }
        let lines = rows.map { "v\($0.version)  \(Util.stamp($0.createdAt))  \($0.reason ?? "-")" }
        return ((["VERSION\tWHEN\tREASON"] + lines).joined(separator: "\n"),
                .array(rows.map { .object(["version": .int($0.version), "at": .string(Util.stamp($0.createdAt)),
                                           "reason": $0.reason.map { JSONValue.string($0) } ?? .null]) }))
    }

    private func itemSetExpiry(_ args: [String: JSONValue]) throws -> (String, JSONValue) {
        let item = try findItem(args)
        let ts = try expiryArg(args)
        let updated = try vault.setExpiry(item: item, to: ts, actor: auditActor)
        return ("\(item.name) 的到期时间：\(ts.map { Util.stamp($0) } ?? "不再过期")（版本还是 v\(updated.version)）",
                .object(["name": .string(item.name), "expires_at": ts.map { JSONValue.int($0) } ?? .null,
                         "version": .int(updated.version)]))
    }

    private func tokenFormats() -> (String, JSONValue) {
        let lines = Tokens.all.map { "\($0.id)\t\($0.issuer.label)\t\($0.usage)" }
        return ((["FORMAT\tWHO\tUSAGE"] + lines).joined(separator: "\n"),
                .array(Tokens.all.map { .object(["id": .string($0.id), "label": .string($0.label),
                                                 "issuer": .string($0.issuer.label), "usage": .string($0.usage),
                                                 "locally_generated": .bool($0.make != nil)]) }))
    }

    private func tokenGenerate(_ args: [String: JSONValue]) throws -> (String, JSONValue) {
        guard let f = try formatArg(args) else {
            throw ToolError(message: "缺参数「format」（token_formats 看有哪些种类）")
        }
        guard let name = stringArg(args, "name") else {
            throw ToolError(message: "得给 name：生成出来直接入库，值不返回（返回就进对话了）")
        }
        let value = try Tokens.generate(as: f.id)
        let item = try vault.addItem(slug: stringArg(args, "project") ?? "default", kind: .token, name: name,
                                     value: Data(value.utf8), hint: f.hint(value),
                                     expiresAt: try expiryArg(args),
                                     environment: stringArg(args, "env") ?? Environment.default, actor: auditActor)
        return ("已存 \(item.projectSlug)/\(item.environment)/token/\(item.name) v\(item.version)"
                + "（\(f.id)，\(item.valueByteCount)B）；值没返回：本机 keyland get \(name) 取",
                .object(["item": itemJSON(item), "format": .string(f.id)]))
    }

    private func auditTail(_ args: [String: JSONValue]) throws -> (String, JSONValue) {
        let raw = args["limit"]?.intValue ?? 30
        let limit = max(1, min(500, raw))
        let rows = try vault.recentAudit(limit: limit)
        if rows.isEmpty { return ("审计是空的", .array([])) }
        let lines = rows.map {
            "\(Util.stamp($0.ts))\t\($0.actor)\t\($0.action)\t\($0.project ?? "-")\t\($0.item ?? "-")"
                + "\t\($0.ok ? "y" : "n")\t\($0.detail ?? "-")"
        }
        return ((["WHEN\tACTOR\tACTION\tPROJECT\tITEM\tOK\tDETAIL"] + lines).joined(separator: "\n"),
                .array(rows.map { .object(["at": .string(Util.stamp($0.ts)), "actor": .string($0.actor),
                                           "action": .string($0.action),
                                           "project": $0.project.map { JSONValue.string($0) } ?? .null,
                                           "item": $0.item.map { JSONValue.string($0) } ?? .null,
                                           "ok": .bool($0.ok),
                                           "detail": $0.detail.map { JSONValue.string($0) } ?? .null]) }))
    }
}
