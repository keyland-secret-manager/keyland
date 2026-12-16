import Foundation

/// 路由：纯函数，输入请求 + 传输类型，输出响应。放 agent 里跑，单元里直接调（不用起 socket）。
///
/// 两套面（DESIGN §6）：
/// - `transport == .tcp`（127.0.0.1 上的 HTTP）：只放 Infisical 兼容的**只读**面，必须带 bearer。
/// - `transport == .uds`（`agent.sock`）：自家产品的面，文件权限 0600 就是凭据，不再要 bearer，能解密。
///
/// 两者的边界是硬性的：TCP 上任何 `/v1/*` 一律 404（连"存在"都不承认），UDS 上不放**改库**的写操作（M2 只做读）；
/// `/v1/ssh/unlock|lock` 只改内存里的签名材料与审计，不动库。

/// 路由里主动抛的业务错误（带 HTTP 状态码）。
public struct APIFailure: Error {
    public let status: Int
    public let message: String
    public let code: String?

    public init(_ status: Int, _ message: String, code: String? = nil) {
        self.status = status
        self.message = message
        self.code = code
    }
}

public struct AgentRouter {
    public enum Transport: Sendable {
        case tcp
        case uds

        public var auditActor: String {
            switch self {
            case .tcp: return "http:tcp"
            case .uds: return "http:uds"
            }
        }
    }

    public static let version = "0.3.17"

    public let vault: Vault
    public let bearer: String
    public let startedAt: Int
    /// agent 起了 `ssh.sock` 时才有；自家面靠它列/解锁 ssh 身份
    public let keyring: (any SSHAgentKeyring)?
    /// bearer 被拒的审计（带合并窗口），见 `AuthFailureLog`
    public let authFailures: AuthFailureLog

    /// 通知授权状态探针（issue #6）：宿主（menu/serve）注入 —— Core 不碰 UserNotifications。
    public let notifyStatus: (@Sendable () -> String)?
    /// 开机启动开关（登录项）。宿主注入 —— Core 不碰 ServiceManagement。
    public let loginItem: (any LoginItemControlling)?

    public init(vault: Vault, bearer: String, startedAt: Int = Util.now(),
                keyring: (any SSHAgentKeyring)? = nil,
                notifyStatus: (@Sendable () -> String)? = nil,
            loginItem: (any LoginItemControlling)? = nil) {
        self.vault = vault
        self.bearer = bearer
        self.startedAt = startedAt
        self.keyring = keyring
        self.notifyStatus = notifyStatus
        self.loginItem = loginItem
        self.authFailures = AuthFailureLog(vault: vault)
    }

    public func handle(_ req: HTTPRequest, transport: Transport) -> HTTPResponse {
        switch transport {
        case .tcp: return handleTCP(req)
        case .uds: return handleUDS(req)
        }
    }

    // MARK: - TCP（Infisical 兼容面）

    /// 三种被拒分开记：「缺 Authorization」是客户端压根没配（`--domain` 忘了带 token 最常见），
    /// 「不是 Bearer 方案」是配错了格式，「bearer 不匹配」才是拿错凭据 —— 也只有这一种是
    /// "有人在乱试"的信号。话里不许出现 token 的任何片段，审计表是明文可见的。
    static func bearerRejectReason(_ req: HTTPRequest) -> String {
        guard let auth = req.header("authorization") else { return "TCP 401：缺 Authorization" }
        let parts = auth.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else {
            return "TCP 401：Authorization 不是 Bearer 方案"
        }
        return "TCP 401：bearer 不匹配"
    }

    private func handleTCP(_ req: HTTPRequest) -> HTTPResponse {
        let path = req.path
        // 健康检查不带机密信息，允许匿名（`keyland url` 用它探活）
        if req.method == "GET", path == "/v1/health" || path == "/api/status" {
            return .json(200, .object([
                "status": .string("ok"),
                "agent": .string("keyland"),
                "version": .string(Self.version),
                "startedAt": .int(startedAt),
            ]))
        }
        // 自家面在 TCP 上不承认存在
        if path.hasPrefix("/v1/") { return notFound() }
        // universal-auth 是"拿 token"的端点，卡在读 bearer 后面就没意义了；它自己验 clientSecret
        if req.method == "POST", path == "/api/v1/auth/universal-auth/login" {
            return universalAuthLogin(req)
        }
        // 管理页的壳匿名给（页面本身没数据，token 在 URL fragment 里，请求都不带它）；
        // 它要用的接口全卡在 bearer 后面
        if req.method == "GET", path == "/manage" || path == "/manage/" {
            return Self.manageShell
        }
        guard let token = req.bearerToken(), ConstTime.equals(token, bearer) else {
            authFailures.record(actor: Transport.tcp.auditActor, reason: Self.bearerRejectReason(req))
            // 401 会被官方 CLI 原样打印它的 message（S10 §2.1）
            return .apiError(401, "keyland: token not accepted", code: "UnauthorizedError")
        }

        switch (req.method, path) {
        case ("GET", "/api/v4/secrets"):
            return readSecrets(req)
        case ("GET", "/api/v1/identities/details"):
            return .json(200, .object([
                "identityDetails": .object([
                    "organization": .object([
                        "id": .string(vault.installId ?? "keyland"),
                        "name": .string("keyland"),
                        "slug": .string("keyland"),
                    ])
                ])
            ]))
        case ("GET", "/api/v1/keys"):
            return manageList()
        case ("POST", "/api/v1/ssh-keys"):
            return manageCreateSSHKey(req)
        case ("POST", "/api/v1/ssh-keys/public"):
            return managePublicKey(req)
        case ("POST", "/api/v1/ssh-keys/install"):
            return manageInstallSSHKey(req)
        case ("POST", "/api/v1/tokens"):
            return manageCreateToken(req)
        case ("POST", "/api/v1/ssh-keys/copies"):
            return manageCopies(req)
        case ("DELETE", "/api/v1/keys"):
            return manageDelete(req)
        case ("GET", "/api/v1/formats"):
            return manageFormats()
        case ("GET", "/api/v1/plugins"):
            return managePlugins()
        case ("POST", "/api/v1/plugins/install"):
            return managePluginInstall(req)
        case ("POST", "/api/v1/plugins/update"):
            return managePluginUpdate()
        case ("DELETE", "/api/v1/plugins"):
            return managePluginRemove(req)
        case ("GET", "/api/v1/marketplace"):
            return manageMarketplace()
        case ("POST", "/api/v1/marketplace"):
            return manageMarketAdd(req)
        case ("DELETE", "/api/v1/marketplace"):
            return manageMarketRemove(req)
        case ("POST", "/api/v1/ssh-keys/import"):
            return manageImport(req)
        case ("GET", "/api/v1/settings"):
            return manageSettings()
        case ("PATCH", "/api/v1/settings"):
            return manageSettingsPatch(req)
        case ("POST", "/api/v1/settings/check-update"):
            return manageSettingsCheckUpdate()
        case ("POST", "/api/v1/tokens/import"):
            return manageTokenImport(req)
        case ("PUT", "/api/v1/tokens"):
            return manageTokenUpdate(req)
        case ("PATCH", "/api/v1/keys/meta"):
            return manageKeysMeta(req)
        case ("GET", "/api/v1/keys/history"):
            return manageKeysHistory(req)
        case ("POST", "/api/v1/plugins/steps"):
            return managePluginsSteps(req)
        case ("POST", "/api/v1/plugins/health"):
            return managePluginsHealth(req)
        case ("GET", "/api/v1/sync/status"):
            return manageSyncStatus()
        case ("POST", "/api/v1/sync/push"):
            return manageSyncPush(req)
        case ("POST", "/api/v1/sync/pull"):
            return manageSyncPull(req)
        default:
            break
        }
        if req.method == "GET", path.hasPrefix("/api/v1/projects/"),
           path.count > "/api/v1/projects/".count {
            // 寻址有三种：裸 id、裸 slug，以及新版 CLI 的 `slug/<slug>`
            // （`infisical secrets-manager projects get work` 打的就是最后这种）。
            var ref = String(path.dropFirst("/api/v1/projects/".count))
            if ref.hasPrefix("slug/") { ref = String(ref.dropFirst("slug/".count)) }
            return projectDetails(ref)
        }
        if req.method == "GET", path == "/api/v1/projects" {
            do {
                let ps = try vault.allProjects()
                return .json(200, .object(["projects": .array(ps.map { p in
                    .object(["id": .string(p.id), "slug": .string(p.slug), "name": .string(p.name)])
                })]))
            } catch let e as KeylandError {
                return .apiError(500, e.message)
            } catch {
                return .apiError(500, "\(error)")
            }
        }
        return notFound()
    }

    // MARK: - 管理面（`/manage` 页的口子；除壳外全部卡 bearer）

    static let manageShell = HTTPResponse(
        status: 200,
        headers: ["Content-Type": "text/html; charset=utf-8",
                  "Content-Security-Policy": "default-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'"],
        body: Data(ManagePage.html.utf8))

    private func manageList() -> HTTPResponse {
        do {
            let items = try vault.items()
            return .json(200, .object(["items": .array(items.map { Self.itemJSON($0, value: nil) })]))
        } catch { return .apiError(500, "\(error)") }
    }

    private func manageCreateSSHKey(_ req: HTTPRequest) -> HTTPResponse {
        guard let body = try? JSON.parse(req.body) else { return .apiError(400, "要 JSON body") }
        var name = body["name"]?.stringValue ?? ""
        guard let project = body["project"]?.stringValue, !project.isEmpty else {
            return .apiError(400, "要 project（条目所在项目，不再静默回退 default —— issue #2）")
        }
        let env = body["env"]?.stringValue ?? Environment.default
        let typeRaw = body["type"]?.stringValue ?? SSHKey.KeyType.ed25519.rawValue
        guard let type = SSHKey.KeyType(rawValue: typeRaw) else {
            return .apiError(400, "type 只认 \(SSHKey.KeyType.allCases.map { $0.rawValue }.joined(separator: "/"))")
        }
        if name.isEmpty {
            // 留空 = OpenSSH 默认名（issue #8）：id_ed25519 / id_ecdsa / id_rsa，重名加 _2
            let existing = (try? vault.items(slug: project, environment: env)) ?? []
            name = SSHKey.uniqueName(SSHKey.defaultName(for: type)) { n in existing.contains { $0.name == n } }
        }
        var expiresAt: Int?
        if let e = body["expires"]?.stringValue, !e.isEmpty {
            guard let ts = Util.parseLocalDate(e) else {
                return .apiError(400, "expires 要 YYYY-MM-DD，例 2027-01-31")
            }
            expiresAt = ts
        } else if let ts = body["expiresAt"]?.intValue {
            expiresAt = ts
        }
        do {
            let made = try SSHKey.generate(type, comment: body["comment"]?.stringValue ?? "keyland \(name)")
            let item = try vault.addItem(slug: project, kind: .sshKey, name: name,
                                         value: made.privatePEM, hint: made.fingerprint,
                                         expiresAt: expiresAt, environment: env, actor: "page")
            return .json(201, .object([
                "name": .string(name),
                "fingerprint": .string(made.fingerprint),
                "publicKey": .string(made.publicLine),
                "item": Self.itemJSON(item, value: nil),
            ]))
        } catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    private func manageCreateToken(_ req: HTTPRequest) -> HTTPResponse {
        guard let body = try? JSON.parse(req.body),
              let name = body["name"]?.stringValue, !name.isEmpty else {
            return .apiError(400, "要 name（条目名）")
        }
        guard let project = body["project"]?.stringValue, !project.isEmpty else {
            return .apiError(400, "要 project（条目所在项目，不再静默回退 default —— issue #2）")
        }
        let env = body["env"]?.stringValue ?? Environment.default
        let formatID = body["format"]?.stringValue ?? "hex32"
        var expiresAt: Int?
        if let e = body["expires"]?.stringValue, !e.isEmpty {
            guard let ts = Util.parseLocalDate(e) else {
                return .apiError(400, "expires 要 YYYY-MM-DD，例 2027-01-31")
            }
            expiresAt = ts
        } else if let ts = body["expiresAt"]?.intValue {
            expiresAt = ts
        }
        do {
            // 生成方案：内置 Tokens 优先，插件的 `generate` 钩子兜底 —— 方案本身走插件
            let runner = PluginRunner(plugins: Plugins.discover(paths: vault.paths))
            let value: String
            do { value = try SchemeGen.generate(formatID, runner: runner) }
            catch let e as KeylandError { return .apiError(400, e.message) }
            let hint = Tokens.find(formatID)?.hint(value)
            let item = try vault.addItem(slug: project, kind: .token, name: name,
                                         value: Data(value.utf8), hint: hint,
                                         expiresAt: expiresAt, environment: env, actor: "page")
            // 值的出口只有这一次（创建响应）；存量值不走 HTTP —— 那是菜单/CLI 的线
            return .json(201, .object([
                "name": .string(name),
                "hint": .string(hint ?? "-"),
                "value": .string(value),
                "item": Self.itemJSON(item, value: nil),
            ]))
        } catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    private func managePublicKey(_ req: HTTPRequest) -> HTTPResponse {
        guard let body = try? JSON.parse(req.body),
              let name = body["name"]?.stringValue, !name.isEmpty else {
            return .apiError(400, "要 name（条目名）")
        }
        guard let project = body["project"]?.stringValue, !project.isEmpty else {
            return .apiError(400, "要 project（条目所在项目，不再静默回退 default —— issue #2）")
        }
        let env = body["env"]?.stringValue ?? Environment.default
        do {
            guard let item = try vault.item(slug: project, name: name, kind: .sshKey, environment: env) else {
                return .apiError(404, "没有 ssh_key \(name)")
            }
            let value = try vault.reveal(item: item, actor: "page")
            let parsed = try SSHKey.parsePrivate(value)
            guard let blob = parsed.publicKeyBlob,
                  let line = SSHKey.publicKeyLine(blob: blob, comment: name) else {
                return .apiError(422, "这把 key 推不出公钥（老式 PEM）")
            }
            return .json(200, .object(["publicKey": .string(line)]))
        } catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    /// 把一把 ssh_key 写进 `~/.ssh/<name>`（0600 + `.pub` 0644）—— 网页上的「装进 ~/.ssh」走这条。
    private func manageInstallSSHKey(_ req: HTTPRequest) -> HTTPResponse {
        guard let body = try? JSON.parse(req.body),
              let name = body["name"]?.stringValue, !name.isEmpty else {
            return .apiError(400, "要 name（条目名）")
        }
        guard let project = body["project"]?.stringValue, !project.isEmpty else {
            return .apiError(400, "要 project（条目所在项目，不再静默回退 default —— issue #2）")
        }
        let env = body["env"]?.stringValue ?? Environment.default
        do {
            guard let item = try vault.item(slug: project, name: name, kind: .sshKey, environment: env) else {
                return .apiError(404, "没有 ssh_key \(name)")
            }
            let value = try vault.reveal(item: item, actor: "page")
            let parsed = try SSHKey.parsePrivate(value)
            guard let blob = parsed.publicKeyBlob,
                  let line = SSHKey.publicKeyLine(blob: blob, comment: name) else {
                return .apiError(422, "这把 key 推不出公钥（老式 PEM）")
            }
            // 两个落点各自开关：~/.ssh（私钥 0600 + pub）与 iCloud（**只放公钥**）。
            var resp: [String: JSONValue] = ["publicKey": .string(line)]
            if body["dotssh"]?.boolValue ?? true {
                switch try SSHKey.installToDotSSH(name: name, privatePEM: value, publicLine: line,
                                                  force: body["force"]?.boolValue ?? false) {
                case .installed(let path, let backups):
                    resp["path"] = .string(path)
                    if !backups.isEmpty { resp["backups"] = .array(backups.map { .string($0) }) }
                case .alreadyInstalled(let path):
                    resp["path"] = .string(path)
                case .conflict(let path, let occupant):
                    // 重名且是**另一把** key：409 带上对方指纹，覆盖/换名由人定
                    return .json(409, .object([
                        "message": .string("~/.ssh/\(name) 被另一把 key 占着：\(occupant)"),
                        "error": .string("Conflict"),
                        "path": .string(path),
                        "occupant": .string(occupant),
                    ]))
                }
            }
            if body["icloud"]?.boolValue ?? false {
                guard Settings.isOn(vault, Settings.cloudKey) else {
                    return .apiError(400, "云开关是关的（keyland config cloud on 才往 iCloud 放东西）")
                }
                resp["icloudPath"] = .string(try SSHKey.installPublicToICloud(name: name, publicLine: line))
            }
            return .json(200, .object(resp))
        } catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }
    /// 生成方案列表（页面的下拉）：内置能造的 + 插件 `generate` 钩子声明的。
    private func manageFormats() -> HTTPResponse {
        let runner = PluginRunner(plugins: Plugins.discover(paths: vault.paths))
        let list = SchemeGen.list(runner: runner)
        return .json(200, .object(["formats": .array(list.map {
            .object(["id": .string($0.id), "label": .string($0.label), "source": .string($0.source)])
        })]))
    }

    // MARK: - 插件与市场（照 Claude Code 的 marketplace 模式：市场 = 仓库 + marketplace.json）

    private func managePlugins() -> HTTPResponse {
        let plugins = Plugins.discover(paths: vault.paths)
        return .json(200, .object(["plugins": .array(plugins.map { p in
            var obj: [String: JSONValue] = [
                "name": .string(p.manifest.name),
                "label": .string(p.manifest.label),
                "hooks": .array(p.manifest.hooks.keys.sorted().map { .string($0) }),
                "formats": .array(p.manifest.formats.map { .string($0) }),
                "usable": .bool(p.usable),
                "problems": .array(p.problems.map { .string($0) }),
                "hasRecord": .bool(PluginInstaller.readRecord(in: p.dir) != nil),
            ]
            if let rec = PluginInstaller.readRecord(in: p.dir) {
                obj["source"] = .string(rec.source)
                if let m = rec.market { obj["market"] = .string(m) }
            }
            return .object(obj)
        })]))
    }

    private func managePluginInstall(_ req: HTTPRequest) -> HTTPResponse {
        guard let body = try? JSON.parse(req.body) else { return .apiError(400, "要 JSON body") }
        let force = body["force"]?.boolValue ?? false
        do {
            // 两种点法：市场里的名字（可选指定市场），或直接给 source（zip / 目录基址 / 本地）
            let source: String
            var market: String? = body["market"]?.stringValue
            var pluginName: String? = body["name"]?.stringValue
            if let s = body["source"]?.stringValue, !s.isEmpty {
                source = s
            } else if let name = pluginName, !name.isEmpty {
                let hit = try Markets.find(name, vault: vault)
                source = hit.source
                market = hit.plugin.marketID
                pluginName = hit.plugin.name
            } else {
                return .apiError(400, "要 name（市场里的插件名）或 source（zip / 目录基址）")
            }
            let plugin = try PluginInstaller.install(from: source, paths: vault.paths,
                                                     force: force, pluginName: pluginName, market: market)
            return .json(201, .object([
                "name": .string(plugin.manifest.name),
                "label": .string(plugin.manifest.label),
                "hooks": .array(plugin.manifest.hooks.keys.sorted().map { .string($0) }),
                "source": .string(source),
            ]))
        } catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    private func managePluginUpdate() -> HTTPResponse {
        do {
            let results = try PluginInstaller.update(paths: vault.paths)
            return .json(200, .object(["results": .array(results.map {
                .object(["name": .string($0.name), "updated": .bool($0.updated), "note": .string($0.note)])
            })]))
        } catch { return .apiError(500, "\(error)") }
    }

    private func managePluginRemove(_ req: HTTPRequest) -> HTTPResponse {
        guard let body = try? JSON.parse(req.body),
              let name = body["name"]?.stringValue, !name.isEmpty else {
            return .apiError(400, "要 name")
        }
        do {
            try PluginInstaller.remove(named: name, paths: vault.paths)
            return .json(200, .object(["removed": .string(name)]))
        } catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    private func manageMarketplace() -> HTTPResponse {
        let (markets, errors) = Markets.list(vault)
        let installed = Set(Plugins.discover(paths: vault.paths).map { $0.manifest.name })
        return .json(200, .object([
            "markets": .array(markets.map { m in
                .object([
                    "id": .string(m.id),
                    "name": .string(m.name),
                    "description": .string(m.description),
                    "plugins": .array(m.plugins.map { p in
                        .object([
                            "name": .string(p.name),
                            "description": .string(p.description),
                            "category": .string(p.category),
                            "version": p.version.map { .string($0) } ?? .null,
                            "installed": .bool(installed.contains(p.name)),
                        ])
                    }),
                ])
            }),
            "errors": .array(errors.map { .string($0) }),
        ]))
    }

    private func manageMarketAdd(_ req: HTTPRequest) -> HTTPResponse {
        guard let body = try? JSON.parse(req.body),
              let market = body["market"]?.stringValue, !market.isEmpty else {
            return .apiError(400, "要 market（owner/repo 或 URL）")
        }
        do {
            // 先验一遍拉得到 marketplace.json，再进清单（不收瞎写的地址）
            let m = try Markets.fetch(market)
            try Markets.add(market, vault: vault)
            return .json(201, .object(["id": .string(m.id), "name": .string(m.name),
                                       "plugins": .int(m.plugins.count)]))
        } catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    private func manageMarketRemove(_ req: HTTPRequest) -> HTTPResponse {
        guard let body = try? JSON.parse(req.body),
              let market = body["market"]?.stringValue, !market.isEmpty else {
            return .apiError(400, "要 market")
        }
        do {
            try Markets.remove(market, vault: vault)
            return .json(200, .object(["removed": .string(market)]))
        } catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    /// 删除前预览"装出去的副本"（内容哈希一致 = 我们的副本）—— 页面删条目前列给人看。
    private func manageCopies(_ req: HTTPRequest) -> HTTPResponse {
        guard let body = try? JSON.parse(req.body),
              let name = body["name"]?.stringValue, !name.isEmpty else {
            return .apiError(400, "要 name（条目名）")
        }
        guard let project = body["project"]?.stringValue, !project.isEmpty else {
            return .apiError(400, "要 project（条目所在项目，不再静默回退 default —— issue #2）")
        }
        let env = body["env"]?.stringValue ?? Environment.default
        do {
            guard let item = try vault.item(slug: project, name: name, kind: .sshKey, environment: env) else {
                return .apiError(404, "没有 ssh_key \(name)")
            }
            let value = try vault.reveal(item: item, actor: "page")
            let parsed = try? SSHKey.parsePrivate(value)
            let pub = (parsed?.publicKeyBlob.flatMap { SSHKey.publicKeyLine(blob: $0, comment: item.name) }) ?? ""
            let copies = SSHKey.installedCopies(name: item.name, privatePEM: value, publicLine: pub)
            return .json(200, .object(["copies": .array(copies.map {
                .object(["path": .string($0.path), "kind": .string($0.kind), "matches": .bool($0.matches)])
            })]))
        } catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    /// 导入已有私钥（issue #8）：离线解析 openssh-key-v1 → 指纹入库。
    /// 显式同名走三态（同内容=幂等 200 / 异内容=409 带占位指纹）；名字留空按文件名 + 后缀自动取。
    private func manageImport(_ req: HTTPRequest) -> HTTPResponse {
        guard let body = try? JSON.parse(req.body),
              let valueText = body["value"]?.stringValue, !valueText.isEmpty else {
            return .apiError(400, "要 value（私钥 PEM 文本）")
        }
        guard let project = body["project"]?.stringValue, !project.isEmpty else {
            return .apiError(400, "要 project（条目所在项目，不再静默回退 default —— issue #2）")
        }
        let env = body["env"]?.stringValue ?? Environment.default
        let value = Data(valueText.utf8)
        do {
            let parsed = try SSHKey.parsePrivate(value)
            let existing = try vault.items(slug: project, environment: env)
            var name = body["name"]?.stringValue ?? ""
            var item: Item
            if name.isEmpty {
                let base = body["filename"]?.stringValue ?? "id_imported"
                name = SSHKey.uniqueName(base) { n in existing.contains { $0.name == n && $0.kind == .sshKey } }
                item = try vault.addItem(slug: project, kind: .sshKey, name: name, value: value,
                                         hint: parsed.fingerprint,
                                         expiresAt: body["expires"]?.stringValue.flatMap(Util.parseLocalDate),
                                         environment: env, actor: "page")
            } else if let hit = existing.first(where: { $0.name == name && $0.kind == .sshKey }) {
                // 同名只跟 ssh_key 认（同项目/环境允许同名 token）—— issue #12
                if (try vault.plaintext(of: hit)) == value {
                    return .json(200, .object(["name": .string(name), "already": .bool(true),
                                               "fingerprint": .string(hit.publicHint ?? ""),
                                               "item": Self.itemJSON(hit, value: nil)]))
                }
                guard body["force"]?.boolValue ?? false else {
                    let home = NSHomeDirectory()
                    return .json(409, .object([
                        "message": .string("已经有另一把 \(name)（\(hit.publicHint ?? "指纹未知")）"),
                        "error": .string("Conflict"),
                        "occupant": .string(hit.publicHint ?? ""),
                        "conflict": .object(["name": .string(name),
                                             "occupant": .string(hit.publicHint ?? ""),
                                             "path": .string(home + "/.ssh/" + name),
                                             "hasInstalledCopy": .bool(
                                                FileManager.default.fileExists(atPath: home + "/.ssh/" + name))]),
                    ]))
                }
                // 覆盖：换值与指纹，旧值进 item_history（可回滚）
                _ = try vault.update(item: hit, to: value, reason: "导入覆盖", actor: "page")
                var updated = hit
                if let fp = parsed.fingerprint {
                    updated = try vault.setHint(item: updated, to: fp, actor: "page")
                }
                item = updated
            } else {
                item = try vault.addItem(slug: project, kind: .sshKey, name: name, value: value,
                                         hint: parsed.fingerprint,
                                         expiresAt: body["expires"]?.stringValue.flatMap(Util.parseLocalDate),
                                         environment: env, actor: "page")
            }
            var resp: [String: JSONValue] = ["name": .string(name),
                                             "fingerprint": .string(parsed.fingerprint ?? ""),
                                             "item": Self.itemJSON(item, value: nil)]
            if body["install"]?.boolValue ?? false {
                let pub = parsed.publicKeyBlob.flatMap { SSHKey.publicKeyLine(blob: $0, comment: name) } ?? ""
                switch try SSHKey.installToDotSSH(name: name, privatePEM: value, publicLine: pub,
                                                  force: body["installForce"]?.boolValue ?? false) {
                case .installed(let path, let backups):
                    resp["path"] = .string(path)
                    if !backups.isEmpty { resp["backups"] = .array(backups.map { .string($0) }) }
                case .alreadyInstalled(let path):
                    resp["path"] = .string(path)
                case .conflict(let path, let occupant):
                    resp["installConflict"] = .object(["path": .string(path), "occupant": .string(occupant)])
                }
            }
            return .json(201, .object(resp))
        } catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    // MARK: - 设置与 Token 生命周期（issue #6 / #4）

    private func manageSettings() -> HTTPResponse {
        let latest = (try? vault.metaValue("update:latest-tag")) ?? nil
        return .json(200, .object([
            "menuBar": .bool(Settings.isOn(vault, Settings.menuBarKey)),
            "cloud": .bool(Settings.isOn(vault, Settings.cloudKey)),
            "updateAuto": .bool(Settings.isOn(vault, Settings.updateAutoKey)),
            "version": .string(AgentRouter.version),
            "latestTag": latest.map { .string($0) } ?? .null,
            "notify": .string(notifyStatus?() ?? "未知"),
            "launchAtLogin": .bool(LoginItems.launchAtLoginIsOn(vault, via: loginItem)),
            "launchAtLoginNote": loginItem.flatMap { $0.note }.map { .string($0) } ?? .null,
        ]))
    }

    private func manageSettingsPatch(_ req: HTTPRequest) -> HTTPResponse {
        guard let body = try? JSON.parse(req.body) else { return .apiError(400, "要 JSON body") }
        do {
            var changed: [String: JSONValue] = [:]
            for (key, meta) in [("menuBar", Settings.menuBarKey), ("cloud", Settings.cloudKey),
                                ("updateAuto", Settings.updateAutoKey)] {
                if let v = body[key]?.boolValue {
                    try Settings.set(vault, meta, on: v)
                    changed[key] = .bool(v)
                }
            }
            if let v = body["launchAtLogin"]?.boolValue {
                // 没接登录项 ≠ nil（NoLoginItem 也是"没接"）：501 指路（issue #16）
                guard let li = loginItem, li.supported else {
                    return .apiError(501, "这个宿主没接登录项：从 Keyland.app 打开管理页才有开关；纯后台开机走 keyland agent install")
                }
                try LoginItems.setLaunchAtLogin(vault, on: v, via: li)
                changed["launchAtLogin"] = .bool(v)
                if let n = li.note { changed["launchAtLoginNote"] = .string(n) }
            }
            return .json(200, .object(changed.isEmpty ? ["changed": .bool(false)] : changed))
        } catch { return .apiError(500, "\(error)") }
    }

    /// 立即检查更新（issue #6）：和每日 job 同一套规则，结果记 meta 给菜单/页面共用。
    private func manageSettingsCheckUpdate() -> HTTPResponse {
        guard let cur = Semver(AgentRouter.version) else { return .apiError(500, "版本号认不出") }
        do {
            let result = try UpdateCheck.check(current: cur)
            try vault.setMeta("update:latest-tag", result.latest.tag)
            try vault.setMeta("update:latest-url", result.latest.url)
            return .json(200, .object(["upToDate": .bool(result.upToDate), "latest": .string(result.latest.tag),
                                       "url": .string(result.latest.url)]))
        } catch let e as KeylandError { return .apiError(502, e.message) }
        catch { return .apiError(502, "\(error)") }
    }

    /// 录入外部签发 token（issue #4）：format 认得出就校验形状（截断当场拦，force 放行）。
    private func manageTokenImport(_ req: HTTPRequest) -> HTTPResponse {
        guard let body = try? JSON.parse(req.body),
              let value = body["value"]?.stringValue, !value.isEmpty,
              let name = body["name"]?.stringValue, !name.isEmpty else {
            return .apiError(400, "要 name 和 value")
        }
        guard let project = body["project"]?.stringValue, !project.isEmpty else {
            return .apiError(400, "要 project（条目所在项目，不再静默回退 default —— issue #2）")
        }
        let env = body["env"]?.stringValue ?? Environment.default
        var hint = body["hint"]?.stringValue
        if let fid = body["format"]?.stringValue, let f = Tokens.find(fid) {
            if let problem = f.check(value), !(body["force"]?.boolValue ?? false) {
                return .apiError(422, "\(f.label) 形状对不上：\(problem)（确认没错就 force）")
            }
            if hint == nil { hint = f.hint(value) }
        }
        do {
            let item = try vault.addItem(slug: project, kind: .token, name: name, value: Data(value.utf8),
                                         hint: hint,
                                         expiresAt: body["expires"]?.stringValue.flatMap(Util.parseLocalDate),
                                         environment: env, actor: "page")
            return .json(201, .object(["item": Self.itemJSON(item, value: nil)]))
        } catch let e as KeylandError { return .apiError(409, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    /// 更新值（issue #4「更新值」）：旧值进 item_history，可顺带改到期/提示（续期向导走这条）。
    private func manageTokenUpdate(_ req: HTTPRequest) -> HTTPResponse {
        guard let body = try? JSON.parse(req.body),
              let value = body["value"]?.stringValue, !value.isEmpty,
              let name = body["name"]?.stringValue, !name.isEmpty else {
            return .apiError(400, "要 name 和 value")
        }
        guard let project = body["project"]?.stringValue, !project.isEmpty else {
            return .apiError(400, "要 project（条目所在项目，不再静默回退 default —— issue #2）")
        }
        let env = body["env"]?.stringValue ?? Environment.default
        // 先把字段全校验好再动手：不许"报错但已改值"（issue #13）
        var expiresAt: Int? = nil
        var expiresGiven = false
        if let e = body["expires"]?.stringValue {
            expiresGiven = true
            if !e.isEmpty {
                guard let t = Util.parseLocalDate(e) else { return .apiError(400, "expires 要 YYYY-MM-DD") }
                expiresAt = t
            }
        }
        do {
            // 只认 token：同项目/环境可以有同名 ssh_key，不许碰（issue #13）
            let found: Item?
            if let id = body["id"]?.stringValue, !id.isEmpty {
                found = try vault.items().first { $0.id == id && $0.kind == .token }
            } else {
                found = try vault.item(slug: project, name: name, kind: .token, environment: env)
            }
            guard let item = found else { return .apiError(404, "没有 token \(name)") }
            _ = try vault.update(item: item, to: Data(value.utf8),
                                 reason: body["reason"]?.stringValue ?? "web", actor: "page")
            var latest = item
            if expiresGiven {
                latest = try vault.setExpiry(item: latest, to: expiresAt, actor: "page")
            }
            if let h = body["hint"]?.stringValue {
                latest = try vault.setHint(item: latest, to: h.isEmpty ? nil : h, actor: "page")
            }
            return .json(200, .object(["item": Self.itemJSON(latest, value: nil)]))
        } catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    /// 改到期/提示（issue #4「改到期时间」）。
    private func manageKeysMeta(_ req: HTTPRequest) -> HTTPResponse {
        guard let body = try? JSON.parse(req.body) else { return .apiError(400, "要 JSON") }
        let env = body["env"]?.stringValue ?? Environment.default
        do {
            // 定位：id 优先（网页列表/深链用 id），name+project 兜底（CLI 形状）。
            let found: Item?
            if let id = body["id"]?.stringValue, !id.isEmpty {
                found = try vault.items().first { $0.id == id }
            } else if let name = body["name"]?.stringValue, !name.isEmpty,
                      let project = body["project"]?.stringValue, !project.isEmpty {
                found = try vault.item(slug: project, name: name, kind: nil, environment: env)
            } else {
                return .apiError(400, "要 id，或者 name + project")
            }
            guard var item = found else { return .apiError(404, "没这个条目") }
            if let v = body["expires"] {
                // 显式 null 或空串 = 清掉到期；YYYY-MM-DD = 设置
                let ts: Int?
                if case .null = v {
                    ts = nil
                } else if let s = v.stringValue, s.isEmpty {
                    ts = nil
                } else if let s = v.stringValue, let t = Util.parseLocalDate(s) {
                    ts = t
                } else {
                    return .apiError(400, "expires 要 YYYY-MM-DD，或者 null 清掉")
                }
                item = try vault.setExpiry(item: item, to: ts, actor: "page")
            }
            if let h = body["hint"]?.stringValue {
                item = try vault.setHint(item: item, to: h.isEmpty ? nil : h, actor: "page")
            }
            if let s = body["syncScope"]?.stringValue {
                // "toggle" = 翻一下（作用域芯片的点击），也接受显式 shared/local
                let to = s == "toggle" ? (item.syncScope == "shared" ? "local" : "shared") : s
                item = try vault.updateSyncScope(item: item, to: to, actor: "page")
            }
            return .json(200, .object(["item": Self.itemJSON(item, value: nil)]))
        } catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    /// 版本历史（issue #4）：item_history 的版本/时间/原因，不含值。
    private func manageKeysHistory(_ req: HTTPRequest) -> HTTPResponse {
        let name = req.queryParam("name") ?? ""
        let idParam = req.queryParam("id") ?? ""
        guard !name.isEmpty || !idParam.isEmpty else { return .apiError(400, "要 ?id= 或 ?name=") }
        let project = req.queryParam("project") ?? "default"
        let env = req.queryParam("env") ?? Environment.default
        do {
            let found: Item?
            if !idParam.isEmpty {
                found = try vault.items().first { $0.id == idParam }
            } else {
                found = try vault.item(slug: project, name: name, kind: nil, environment: env)
            }
            guard let item = found else { return .apiError(404, "没有 \(name)") }
            let rows = try vault.history(itemId: item.id)
            return .json(200, .object(["history": .array(rows.map {
                .object(["version": .int($0.version), "createdAt": .int($0.createdAt),
                         "reason": $0.reason.map { .string($0) } ?? .null])
            })]))
        } catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    /// 续期向导步骤（issue #4）：插件 `install` 钩子的 steps 给网页渲染。
    private func managePluginsSteps(_ req: HTTPRequest) -> HTTPResponse {
        guard let body = try? JSON.parse(req.body),
              let name = body["name"]?.stringValue, !name.isEmpty else {
            return .apiError(400, "要 name")
        }
        guard let project = body["project"]?.stringValue, !project.isEmpty else {
            return .apiError(400, "要 project（条目所在项目，不再静默回退 default —— issue #2）")
        }
        let env = body["env"]?.stringValue ?? Environment.default
        do {
            let found: Item?
            if let id = body["id"]?.stringValue, !id.isEmpty {
                found = try vault.items().first { $0.id == id }
            } else {
                found = try vault.item(slug: project, name: name, kind: nil, environment: env)
            }
            guard let item = found else { return .apiError(404, "没有 \(name)") }
            let format = body["format"]?.stringValue.flatMap(Tokens.find)
            let runner = PluginRunner(plugins: Plugins.discover(paths: vault.paths))
            let steps = try runner.installSteps(item: item, format: format,
                                                reason: body["reason"]?.stringValue ?? "renew", value: nil)
            return .json(200, .object(["steps": .array(steps.map {
                .object(["kind": .string($0.kind.rawValue),
                         "label": .string($0.line(fallbackName: item.name)),
                         "url": $0.url.map { .string($0) } ?? .null,
                         "name": $0.name.map { .string($0) } ?? .null,
                         "command": $0.command.map { .string($0) } ?? .null])
            })]))
        } catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    /// 健康检查（issue #4）：给 name 查一条，不给就整库。
    private func managePluginsHealth(_ req: HTTPRequest) -> HTTPResponse {
        // 参数 body 优先、query 兜底（网页发 body —— issue #14）；单条检查要 project，不静默回退 default
        let body = (try? JSON.parse(req.body)) ?? .object([:])
        func field(_ key: String) -> String? { body[key]?.stringValue ?? req.queryParam(key) }
        let name = field("name") ?? ""
        let env = field("env") ?? Environment.default
        do {
            var items: [Item] = []
            if !name.isEmpty {
                let found: Item?
                if let id = field("id"), !id.isEmpty {
                    found = try vault.items().first { $0.id == id }
                } else if let project = field("project"), !project.isEmpty {
                    found = try vault.item(slug: project, name: name, kind: nil, environment: env)
                } else {
                    return .apiError(400, "单条检查要 project（或者给 id）—— issue #2 的规矩")
                }
                guard let item = found else { return .apiError(404, "没有 \(name)") }
                items = [item]
            } else {
                items = try vault.items()
            }
            let findings = HealthChecks.run(plugins: Plugins.discover(paths: vault.paths), items: items,
                                            reason: "web") { _ in nil }
            return .json(200, .object(["findings": .array(findings.map {
                .object(["plugin": .string($0.plugin),
                         "item": $0.item.map { .string($0.name) } ?? .null,
                         "state": .string($0.state.rawValue),
                         "detail": .string($0.detail)])
            })]))
        } catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    // MARK: - 同步（issue #5：网页推拉）

    private func manageSyncStatus() -> HTTPResponse {
        do {
            let store = BackupStore(paths: vault.paths, installTag: vault.installId ?? "")
            let st = try Sync.status(vault: vault, store: store)
            let all = try vault.items()
            return .json(200, .object([
                "cloudAvailable": .bool(st.cloudAvailable),
                "cloudEnabled": .bool(Settings.isOn(vault, Settings.cloudKey)),
                "cloudFiles": .array(st.cloudFiles.map { .string($0.lastPathComponent) }),
                "localFiles": .array(st.localFiles.map { .string($0.lastPathComponent) }),
                "lastPushAt": st.lastPushAt.map { .int($0) } ?? .null,
                "lastPullAt": st.lastPullAt.map { .int($0) } ?? .null,
                "shared": .int(all.filter { $0.syncScope == "shared" }.count),
                "localOnly": .int(all.filter { $0.syncScope != "shared" }.count),
            ]))
        } catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    /// 推一份去 iCloud（只出 `shared` 作用域条目）。
    /// `mode`：`managed` 本机 KEK 派生；`generate` 现场生成口令（回一次）；`manual` 用 `passphrase`。
    /// `storeAs` 给了名字就把口令托管进恢复口令库（`icloud` 决定要不要交 iCloud 钥匙串）。
    private func manageSyncPush(_ req: HTTPRequest) -> HTTPResponse {
        guard let body = try? JSON.parse(req.body) else { return .apiError(400, "要 JSON") }
        let mode = body["mode"]?.stringValue ?? "managed"
        do {
            let store = BackupStore(paths: vault.paths, installTag: vault.installId ?? "")
            let key: Data
            var kdf: BackupKDF = .kekHKDF
            var rounds: UInt32 = 0
            var salt: Data? = nil
            var shown: String? = nil
            var phraseToStore: String? = nil // generate/manual 的口令，push 完才托管（条目名带文件名 —— issue #17）
            if mode == "managed" {
                key = Backup.deriveKey(kek: try vault.kek())
            } else {
                let p: String
                if mode == "generate" {
                    p = Backup.generatePassphrase()
                    shown = p
                } else {
                    p = body["passphrase"]?.stringValue ?? ""
                    if let why = Backup.passphraseProblem(p) { return .apiError(400, why) }
                }
                let s = Util.randomBytes(Backup.saltSize)
                rounds = Backup.defaultRounds
                key = Backup.deriveKey(passphrase: p, salt: s, rounds: rounds)
                salt = s
                kdf = .pbkdf2SHA512
                phraseToStore = p
            }
            let res = try Sync.push(vault: vault, store: store, key: key, kdf: kdf, rounds: rounds, salt: salt,
                                    toCloud: Settings.isOn(vault, Settings.cloudKey), // 云开关把门（issue #11）
                                    only: { $0.syncScope == "shared" })
            var resp: [String: JSONValue] = [
                "local": .string(res.local.path),
                "cloud": res.cloud.map { .string($0.path) } ?? .null,
                "items": .int(res.items),
                "passphrase": shown.map { .string($0) } ?? .null, // 只有 generate 才回，回一次
            ]
            // 托管口令：等备份文件名出来再存，条目名带文件名 —— 每份备份的口令各自保留（issue #17）
            if let name = body["storeAs"]?.stringValue, !name.isEmpty, let p = phraseToStore {
                // warning 是"存哪了"的提示（比如文件模式），不是拦路 —— 能存就存（issue #17）
                let rec = Recoveries.fromEnvironment(dataDir: vault.paths.dir)
                let entryName = name + "-" + res.local.lastPathComponent
                do {
                    try rec.save(RecoveryEntry(name: entryName, passphrase: p,
                                               backupFile: res.local.lastPathComponent,
                                               installTag: vault.installId.map { String($0.prefix(8)) },
                                               synchronizable: body["icloud"]?.boolValue ?? false,
                                               savedAt: Util.now()))
                    resp["storedAs"] = .string(entryName)
                    if let w = rec.warning { resp["storedNote"] = .string(w) }
                } catch {
                    resp["storedWarning"] = .string("托管没成功：\(error)（口令只显示这一次，自己收好）")
                }
            }
            return .json(200, .object(resp))
        } catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    /// 拉云端最新那份（或 `file`）并 merge。`dryRun` 只报不动手。
    /// `preferCloud` 是坐标串（每行一条 `项目/环境/kind/名字`），里面选「云端赢」，其余冲突本地赢。
    private func manageSyncPull(_ req: HTTPRequest) -> HTTPResponse {
        guard let body = try? JSON.parse(req.body) else { return .apiError(400, "要 JSON") }
        do {
            let store = BackupStore(paths: vault.paths, installTag: vault.installId ?? "")
            let source: URL
            if let f = body["file"]?.stringValue {
                source = URL(fileURLWithPath: (f as NSString).expandingTildeInPath)
            } else {
                guard let newest = try store.cloudList().first else {
                    return .apiError(400, "iCloud 的 keyland/ 里没有备份 —— 先推一份，或者 file 指一份本地 .klb")
                }
                source = newest
            }
            try BackupStore.ensureDownloaded(source)
            guard let bytes = FileManager.default.contents(atPath: source.path) else {
                return .apiError(400, "读不到 \(source.path)")
            }
            let params = try Backup.parameters(of: bytes)
            // kdf 与口令模式对不上就直说，别给人含糊的"解不开"（issue #10）
            let pullMode = body["mode"]?.stringValue ?? "managed"
            if pullMode == "manual" && params.kdf == .kekHKDF {
                return .apiError(400, "这备份是本机 KEK 加密的，不用口令 —— 口令来源选「托管（本机 KEK）」")
            }
            if pullMode != "manual" && params.kdf == .pbkdf2SHA512 {
                return .apiError(400, "这备份是口令加密的 —— 口令来源选「输入口令」并带上推送时的口令")
            }
            let key: Data
            if pullMode == "manual" {
                let p = body["passphrase"]?.stringValue ?? ""
                if let why = Backup.passphraseProblem(p) { return .apiError(400, why) }
                key = Backup.deriveKey(passphrase: p, salt: params.salt, rounds: params.rounds)
            } else {
                key = Backup.deriveKey(kek: try vault.kek())
            }
            var prefer: [String: String] = [:]
            for coord in (body["preferCloud"]?.stringValue ?? "").split(separator: "\n") {
                prefer[String(coord)] = "cloud"
            }
            let res = try Sync.pull(vault: vault, store: store, key: key,
                                    file: source, dryRun: body["dryRun"]?.boolValue ?? false, prefer: prefer)
            return .json(200, .object([
                "source": .string(res.source.path),
                "items": .int(res.items),
                "written": .int(res.report.written),
                "skipped": .int(res.report.skipped),
                "conflicts": .array(res.report.conflicts.map { .string($0) }),
                "overwritten": .array(res.report.overwritten.map { .string($0) }),
                "dryRun": .bool(res.report.dryRun),
            ]))
        } catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    private func manageDelete(_ req: HTTPRequest) -> HTTPResponse {
        guard let body = try? JSON.parse(req.body),
              let name = body["name"]?.stringValue, !name.isEmpty else {
            return .apiError(400, "要 name（条目名）")
        }
        guard let project = body["project"]?.stringValue, !project.isEmpty else {
            return .apiError(400, "要 project（条目所在项目，不再静默回退 default —— issue #2）")
        }
        let env = body["env"]?.stringValue ?? Environment.default
        let kind = body["kind"]?.stringValue.flatMap(ItemKind.init(rawValue:))
        let purge = body["purge"]?.boolValue ?? false
        do {
            guard let item = try vault.item(slug: project, name: name, kind: kind, environment: env) else {
                return .apiError(404, "没有这条：\(project)/\(env)/\(name)")
            }
            // 先认副本（哈希一致 = 我们的），purge 才一起删 —— 条目没了就对不了哈希
            var deletedCopies: [String] = []
            var skipped: [String] = []
            if item.kind == .sshKey {
                let value = try vault.reveal(item: item, actor: "page")
                let parsed = try? SSHKey.parsePrivate(value)
                let pub = (parsed?.publicKeyBlob.flatMap { SSHKey.publicKeyLine(blob: $0, comment: item.name) }) ?? ""
                for c in SSHKey.installedCopies(name: item.name, privatePEM: value, publicLine: pub) {
                    if c.matches {
                        if purge { try? FileManager.default.removeItem(atPath: c.path); deletedCopies.append(c.path) }
                        else { skipped.append(c.path) }
                    } else {
                        skipped.append(c.path + "（内容不一样，没动）")
                    }
                }
            }
            try vault.delete(item: item, actor: "page")
            return .json(200, .object(["deleted": .string(name),
                                       "deletedCopies": .array(deletedCopies.map { .string($0) }),
                                       "skipped": .array(skipped.map { .string($0) })]))
        } catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    /// `GET /api/v4/secrets` —— 官方 CLI 唯一的读端点（S10 §2.1）。
    /// 参数吃 projectId（这里是我们的 slug 或项目 id，Store 两个都认）、environment、secretPath、
    /// expandSecretReferences。`imports` 恒为 `[]`（我们没有导入概念）。
    private func readSecrets(_ req: HTTPRequest) -> HTTPResponse {
        let projectRef = req.queryParam("projectId") ?? req.queryParam("workspaceId") ?? "default"
        let environment = req.queryParam("environment") ?? Environment.default
        let secretPath = req.queryParam("secretPath") ?? "/"
        let expand = req.queryParam("expandSecretReferences").map { $0 != "false" } ?? true
        // 我们的条目没有层级，非根路径判成"路径不存在"，与官方语义一致（CLI 会原样打印 message）
        guard secretPath == "/" || secretPath.isEmpty else {
            return .apiError(404, "keyland: 没有 \(secretPath) 这个路径（条目不分目录）", code: "SecretPathNotFound")
        }
        guard Environment.valid(environment) else {
            return .apiError(404, "keyland: 环境 \(environment) 不存在", code: "SecretPathNotFound")
        }
        do {
            guard try vault.project(slug: projectRef) != nil else {
                return .apiError(404, "keyland: 没有项目 \(projectRef)（keyland project ls 看列表）",
                                 code: "SecretPathNotFound")
            }
            let items = try vault.items(slug: projectRef, environment: environment)
            var secrets: [JSONValue] = []
            for it in items {
                // 明文在这一次请求里必然存在于响应体，不做假装的清零
                let plain = try vault.reveal(item: it, actor: Transport.tcp.auditActor)
                var value = String(decoding: plain, as: UTF8.self)
                if expand { value = try expandRefs(value, project: projectRef, env: environment) }
                secrets.append(.object([
                    "id": .string(it.id),
                    "_id": .string(it.id),
                    "workspace": .string(it.projectId),
                    "environment": .string(it.environment),
                    "type": .string("shared"),
                    "secretKey": .string(it.name),
                    "secretValue": .string(value),
                    "secretPath": .string("/"),
                    "secretComment": .null,
                    "createdAt": .int(it.createdAt),
                    "updatedAt": .int(it.updatedAt),
                ]))
            }
            return .json(200, .object(["secrets": .array(secrets), "imports": .array([])]))
        } catch let e as KeylandError {
            return .apiError(500, e.message)
        } catch {
            return .apiError(500, "\(error)")
        }
    }

    /// `{NAME}` 展开（Infisical 的 interpolation）。同名取本环境本项目的条目；
    /// `{{X}}` 是字面量 `{X}`；找不到、绕圈、超过 8 层都把占位原样留着（官方是报错，我们选"不吞值也不炸"）。
    public func expandRefs(_ value: String, project: String, env: String) throws -> String {
        var cache: [String: String] = [:]
        var stack: Set<String> = []
        return try expand(value, project: project, env: env, cache: &cache, stack: &stack, depth: 0)
    }

    /// `depth`/`stack` 必须跨递归共享，否则 `A={B}`、`B={A}` 会一路递归到爆栈。
    private func expand(_ value: String, project: String, env: String, cache: inout [String: String],
                        stack: inout Set<String>, depth: Int) throws -> String {
        var out = ""
        var i = value.startIndex
        while i < value.endIndex {
            let c = value[i]
            if c == "{", value.index(after: i) < value.endIndex, value[value.index(after: i)] == "{" {
                // {{X}} → 字面 {X}
                guard let close = value.range(of: "}}", range: value.index(i, offsetBy: 2)..<value.endIndex) else {
                    out.append(c); i = value.index(after: i); continue
                }
                out.append("{")
                out += String(value[value.index(i, offsetBy: 2)..<close.lowerBound])
                out.append("}")
                i = close.upperBound
                continue
            }
            if c == "{" {
                guard let close = value.range(of: "}", range: value.index(after: i)..<value.endIndex),
                      close.lowerBound > i else { out.append(c); i = value.index(after: i); continue }
                let name = String(value[value.index(after: i)..<close.lowerBound])
                i = close.upperBound
                if name.isEmpty { out.append("{}"); continue }
                if stack.contains(name) || depth >= 8 { out.append("{\(name)}"); continue } // 绕圈/太深：原样留着
                let resolved: String?
                if let hit = cache[name] {
                    resolved = hit
                } else if let it = try vault.item(slug: project, name: name, environment: env) {
                    resolved = String(decoding: try vault.reveal(item: it, actor: Transport.tcp.auditActor), as: UTF8.self)
                    cache[name] = resolved
                } else {
                    resolved = nil
                }
                guard let r = resolved else { out.append("{\(name)}"); continue }
                stack.insert(name)
                out += try expand(r, project: project, env: env, cache: &cache, stack: &stack, depth: depth + 1)
                stack.remove(name)
                continue
            }
            out.append(c)
            i = value.index(after: i)
        }
        return out
    }

    /// `POST /api/v1/auth/universal-auth/login`：官方只消费顶层 `accessToken`，且只要非空
    /// （S10 §2.4：给了个不是 JWT 的串也照打成功横幅）。我们把 clientSecret 当 bearer 校验。
    private func universalAuthLogin(_ req: HTTPRequest) -> HTTPResponse {
        var clientId: String?
        var clientSecret: String?
        if !req.body.isEmpty {
            guard let body = try? JSON.parse(req.body) else {
                return .apiError(400, "keyland: 请求体不是 JSON")
            }
            clientId = body["clientId"]?.stringValue
            clientSecret = body["clientSecret"]?.stringValue
        }
        guard let secret = clientSecret, ConstTime.equals(secret, bearer) else {
            vault.recordAudit(actor: Transport.tcp.auditActor, action: AuditAction.login, project: clientId ?? "?",
                              item: "-", kind: "-", ok: false, detail: "universal-auth clientSecret 不对")
            return .apiError(401, "Invalid credentials", code: "UnauthorizedError")
        }
        vault.recordAudit(actor: Transport.tcp.auditActor, action: AuditAction.login, project: clientId ?? "?",
                          item: "-", kind: "-", ok: true, detail: "universal-auth")
        return .json(200, .object(["accessToken": .string(bearer)]))
    }

    private func projectDetails(_ ref: String) -> HTTPResponse {
        do {
            guard let p = try vault.project(slug: ref) else {
                return .apiError(404, "keyland: 没有项目 \(ref)")
            }
            let envs = try vault.environments(slug: p.slug)
            return .json(200, .object([
                "project": .object([
                    "id": .string(p.id),
                    "slug": .string(p.slug),
                    "name": .string(p.name),
                    "environments": .array(envs.map { e in
                        .object(["id": .string(e), "slug": .string(e), "name": .string(e.capitalized)])
                    }),
                ])
            ]))
        } catch let e as KeylandError {
            return .apiError(500, e.message)
        } catch {
            return .apiError(500, "\(error)")
        }
    }

    private func notFound() -> HTTPResponse { .apiError(404, "keyland: TCP 面上没有这个端点", code: "NotFoundError") }

    // MARK: - UDS（自家面；能解密）

    private func handleUDS(_ req: HTTPRequest) -> HTTPResponse {
        switch (req.method, req.path) {
        case ("GET", "/v1/health"):
            return .json(200, .object([
                "status": .string("ok"), "agent": .string("keyland"), "version": .string(Self.version),
                "install": .string(vault.installId ?? "?"),
            ]))
        case ("GET", "/v1/projects"):
            return uds(req) { _ in
                .object(["projects": .array(try vault.allProjects().map { p in
                    .object(["id": .string(p.id), "slug": .string(p.slug), "name": .string(p.name)])
                })])
            }
        case ("GET", "/v1/items"):
            return uds(req) { req in
                let kind: ItemKind?
                if let k = req.queryParam("kind") {
                    guard let parsed = ItemKind(rawValue: k) else {
                        throw APIFailure(400, "kind 不认识：\(k)")
                    }
                    kind = parsed
                } else {
                    kind = nil
                }
                let items = try vault.items(slug: req.queryParam("project"), kind: kind,
                                            environment: req.queryParam("environment"))
                return .object(["items": .array(items.map { Self.itemJSON($0, value: nil) })])
            }
        case ("POST", "/v1/reveal"):
            return uds(req) { req in
                guard let body = try? JSON.parse(req.body), let id = body["id"]?.stringValue, !id.isEmpty else {
                    throw APIFailure(400, "得给 {\"id\":\"...\"}")
                }
                guard let item = try vault.item(id: id) else { throw APIFailure(404, "没有 id=\(id) 的条目") }
                let value = try vault.reveal(item: item, actor: Transport.uds.auditActor)
                return .object(["item": Self.itemJSON(item, value: .string(Data(value).base64EncodedString()))])
            }
        case ("GET", "/v1/ssh/identities"):
            return uds(req) { _ in
                guard let keyring = self.keyring else {
                    throw APIFailure(503, "这个 agent 没开 ssh.sock（跑 keyland serve）")
                }
                let rows = try keyring.status()
                return .object([
                    "identities": .array(rows.map { r in
                        var o: [String: JSONValue] = [
                            "project": .string(r.project), "environment": .string(r.environment),
                            "name": .string(r.name), "fingerprint": .string(r.fingerprint),
                            "keyType": .string(r.keyType), "usable": .bool(r.usable),
                        ]
                        if let why = r.reason { o["reason"] = .string(why) }
                        if let exp = r.expiresAt { o["unlockExpiresAt"] = .int(exp) }
                        return .object(o)
                    }),
                    "ephemeral": .int(keyring.ephemeralCount()),
                ])
            }
        case ("POST", "/v1/ssh/unlock"):
            return uds(req) { req in
                guard let keyring = self.keyring else {
                    throw APIFailure(503, "这个 agent 没开 ssh.sock（跑 keyland serve）")
                }
                guard let body = try? JSON.parse(req.body),
                      let name = body["name"]?.stringValue, !name.isEmpty else {
                    throw APIFailure(400, "得给 {\"name\":\"...\", \"passphrase\":\"...\"}")
                }
                guard let passphrase = body["passphrase"]?.stringValue, !passphrase.isEmpty else {
                    throw APIFailure(400, "passphrase 是空的")
                }
                var ttl: Int?
                if let t = body["ttl"]?.intValue {
                    guard t > 0 else { throw APIFailure(400, "ttl 得是正整数秒") }
                    ttl = t
                }
                let expiresAt = try keyring.unlock(project: body["project"]?.stringValue,
                                                   environment: body["environment"]?.stringValue,
                                                   name: name, passphrase: passphrase, ttl: ttl)
                var o: [String: JSONValue] = ["unlocked": .string(name)]
                if let e = expiresAt { o["expiresAt"] = .int(e) }
                return .object(o)
            }
        case ("POST", "/v1/ssh/lock"):
            return uds(req) { req in
                guard let keyring = self.keyring else {
                    throw APIFailure(503, "这个 agent 没开 ssh.sock（跑 keyland serve）")
                }
                guard let body = try? JSON.parse(req.body),
                      let name = body["name"]?.stringValue, !name.isEmpty else {
                    throw APIFailure(400, "得给 {\"name\":\"...\"}")
                }
                let done = try keyring.lock(project: body["project"]?.stringValue,
                                            environment: body["environment"]?.stringValue,
                                            name: name)
                return .object(["locked": .bool(done)])
            }
        default:
            return .apiError(404, "keyland: UDS 面上没有这个端点")
        }
    }

    /// UDS 面的错误映射：库里的话直接给用户看，所以 400 带原文。
    private func uds(_ request: HTTPRequest, _ body: (HTTPRequest) throws -> JSONValue) -> HTTPResponse {
        do { return .json(200, try body(request)) }
        catch let e as APIFailure { return .apiError(e.status, e.message, code: e.code) }
        catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    static func itemJSON(_ it: Item, value: JSONValue?) -> JSONValue {
        var obj: [String: JSONValue] = [
            "id": .string(it.id),
            "project": .string(it.projectSlug),
            "environment": .string(it.environment),
            "kind": .string(it.kind.rawValue),
            "name": .string(it.name),
            "version": .int(it.version),
            "bytes": .int(it.valueByteCount),
            "createdAt": .int(it.createdAt),
            "updatedAt": .int(it.updatedAt),
            "syncScope": .string(it.syncScope),
        ]
        if let h = it.publicHint { obj["hint"] = .string(h) }
        if let e = it.expiresAt { obj["expiresAt"] = .int(e) }
        if let v = value { obj["valueBase64"] = v }
        return .object(obj)
    }
}

