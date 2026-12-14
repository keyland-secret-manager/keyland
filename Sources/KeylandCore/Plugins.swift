import Foundation

// 插件钩子（写插件的人看 docs/plugins.md；这里只写实现为什么长这样）。
//
// 插件是**你自己写的脚本**，keyland 不给它沙箱 —— 它以你的用户身份跑，能干的就是你能干的。
// 这里只守三条边界：
//
//   ① 明文只在人显式点头时递给钩子（`--with-value`）。定期 job 那一侧永远不递：
//      没人看着的时候把明文交给第三方脚本，出了事连个证人都没有。递出去的值走
//      `vault.reveal(actor: "plugin:…")`，审计表里留着名字。
//   ② 钩子挂死不拖住调用方：超时杀掉（默认 20s），输出 1 MiB 封顶，stdout 只认 JSON，
//      退出码非 0 带着 stderr 尾巴报错 —— 不静默降级（§6.2）。
//   ③ 目录与脚本形态要正常：普通文件、属主是自己、不被别人写、可执行、不越出插件目录。
//      这不是防护（真要使坏它能使），是把"装错了"当场变成一行报错，
//      而不是三天后一个跑歪的钩子。
//
// 协议：请求 JSON 走 stdin，响应 JSON 走 stdout，超时与非 0 退出都算失败：
//   install → {"steps":[{"kind":"open|input|copy|run|note","label":…,"url":…,"name":…,"prompt":…,"command":…}]}
//   health  → {"state":"ok|warn|error","detail":"…"}
//
// steps 里空数组是错误："没步骤"不是个答案 —— 要人贴值就给一条 kind=input。

// MARK: - 申请 / 续期步骤

public struct PluginStep: Sendable, Equatable {
    /// 一步干什么。未知 kind 直接报错：拼错的步骤悄悄消失，比报错伤人得多。
    public enum Kind: String, Sendable {
        case open    // 打开网页（url）
        case input   // 要人贴一个值回来（贴回来走 keyland set NAME --stdin）
        case copy    // 从库里取某个条目去填表（name）
        case run     // 跑一条命令（command）
        case note    // 就一句话
    }

    public let kind: Kind
    /// 给人看的一行字。没给就按 kind 拼个像样的默认值。
    public let label: String?
    public let url: String?
    /// input / copy 用：input = 值贴回来存进哪个条目名；copy = 从库里取哪一条。
    public let name: String?
    public let prompt: String?
    public let command: String?

    /// 渲染成一行。`fallbackName` 是 input 步骤贴回来的默认条目名（一般就是被操作的那条）。
    public func line(fallbackName: String?) -> String {
        let text = label ?? prompt ?? ""
        switch kind {
        case .open:
            return "→ 打开 \(url ?? "?")" + (text.isEmpty ? "" : "　\(text)")
        case .input:
            let target = name ?? fallbackName ?? "NAME"
            return "→ \(text.isEmpty ? "把新值贴回来" : text)（printf '…' | keyland set \(target) --stdin）"
        case .copy:
            let target = name ?? fallbackName ?? "NAME"
            return "→ 从库里取 \(target) 填过去（keyland get \(target)）" + (text.isEmpty ? "" : "　\(text)")
        case .run:
            return "→ 跑：\(command ?? "?")" + (text.isEmpty ? "" : "　\(text)")
        case .note:
            return "→ \(text)"
        }
    }

    /// 解析一步；坏形状报错带上下文（`where` 由调用方补上插件名与钩子名）。
    static func parse(_ v: JSONValue, where at: String) throws -> PluginStep {
        guard let obj = v.objectValue else { throw KeylandError("\(at)：一步不是 JSON 对象：\(Self.summarize(v))") }
        guard let kindRaw = obj["kind"]?.stringValue, let kind = Kind(rawValue: kindRaw) else {
            throw KeylandError("\(at)：kind 只认 open/input/copy/run/note，收到 \(obj["kind"].map { Self.summarize($0) } ?? "null")")
        }
        func str(_ k: String) -> String? {
            guard let s = obj[k]?.stringValue, !s.isEmpty else { return nil }
            return s
        }
        let step = PluginStep(kind: kind, label: str("label"), url: str("url"),
                              name: str("name"), prompt: str("prompt"), command: str("command"))
        switch kind {
        case .open: guard step.url != nil else { throw KeylandError("\(at)：open 那一步缺 url") }
        case .run: guard step.command != nil else { throw KeylandError("\(at)：run 那一步缺 command") }
        default: break
        }
        return step
    }

    static func summarize(_ v: JSONValue) -> String {
        String(decoding: v.serialized(), as: UTF8.self).prefix(120).description
    }
}

// MARK: - 健康检查

public struct PluginHealth: Sendable, Equatable {
    public enum State: String, Sendable {
        case ok, warn, error
    }

    public let plugin: String
    /// nil = 对整个库/插件的检查，不是针对某条目。
    public let item: Item?
    public let state: State
    public let detail: String

    /// warn/error 才有通知。ok 不打扰人。
    public var notification: NotificationRequest? {
        guard state != .ok else { return nil }
        let what = item.map { "\($0.projectSlug)/\($0.environment)/\($0.name)" } ?? "整体"
        let title = state == .error ? "keyland：\(plugin) 报错" : "keyland：\(plugin) 提醒"
        return NotificationRequest(id: metaKey, title: title, body: "\(what) · \(detail)")
    }

    /// 去重键带上 state 与 detail：同一条不再提醒，detail 变了（新毛病/换说法）就再提醒一次。
    public var metaKey: String {
        let what = item?.id ?? "-"
        return "notify:health:\(plugin):\(what):\(state.rawValue):\(detail)"
    }
}

// MARK: - manifest 与插件本体

public struct PluginManifest: Sendable, Equatable {
    public let name: String
    public let label: String
    /// 这个插件管哪些 token 种类（`keyland gen ls` 的 id）。空 = 不挑种类。
    public let formats: [String]
    /// hook 名 → 插件目录内的相对路径。目前认 install / health。
    public let hooks: [String: String]
    /// 哪些 hook 要拿明文（manifest 里声明了才可能给，而且还要调用方 `--with-value`）。
    public let needsValue: [String]
    /// 秒。1...300，缺省 20。
    public let timeout: Int

    public static let hookNames: [String] = ["install", "health", "generate"]
    public static let defaultTimeout = 20
}

public struct Plugin: Sendable {
    public let dir: URL
    public let manifest: PluginManifest
    /// 非空 = 这个插件不给跑，`plugin ls`/`plugin check` 里把这些话摆出来。
    public let problems: [String]
    public var usable: Bool { problems.isEmpty }

    public func covers(format: String) -> Bool {
        manifest.formats.isEmpty || manifest.formats.contains(format)
    }

    /// 钩子脚本的绝对路径（校验时已经确认过形态）。
    public func script(for hook: String) -> URL? {
        guard let rel = manifest.hooks[hook] else { return nil }
        return dir.appendingPathComponent(rel)
    }
}

public enum Plugins {
    // MARK: - 查找

    /// 查找顺序：`KEYLAND_PLUGIN_PATH`（冒号分隔，开发与"插件放别处"用）在前，
    /// 库目录里的 `plugins/` 在后。同名的在后的那个被跳过并明说（不静默消失）。
    public static func searchDirs(paths: VaultPaths,
                                  env: [String: String] = ProcessInfo.processInfo.environment) -> [URL] {
        var dirs: [URL] = []
        if let raw = env["KEYLAND_PLUGIN_PATH"], !raw.isEmpty {
            for part in raw.split(separator: ":") where !part.isEmpty {
                var p = String(part)
                if p == "~" || p.hasPrefix("~/") {
                    p = NSHomeDirectory() + String(p.dropFirst(1))
                }
                dirs.append(URL(fileURLWithPath: p))
            }
        }
        dirs.append(paths.pluginsDir)
        return dirs
    }

    /// 找到的所有插件。读不懂的目录变成带 problems 的插件（`plugin ls` 里看得见），
    /// 只有"目录里根本没有 plugin.json"算不是插件、静默跳过。
    public static func discover(paths: VaultPaths,
                                env: [String: String] = ProcessInfo.processInfo.environment) -> [Plugin] {
        var found: [Plugin] = []
        var seen: [String: URL] = [:]
        for dir in searchDirs(paths: paths, env: env) {
            let fm = FileManager.default
            guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                            options: [.skipsHiddenFiles]) else { continue }
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: entry.path, isDirectory: &isDir), isDir.boolValue else { continue }
                let manifestURL = entry.appendingPathComponent("plugin.json")
                guard fm.fileExists(atPath: manifestURL.path) else { continue }
                let plugin = load(dir: entry, manifestURL: manifestURL)
                if let prior = seen[plugin.manifest.name] {
                    found.append(Plugin(dir: plugin.dir, manifest: plugin.manifest,
                                        problems: ["和 \(prior.path) 同名，按查找顺序被跳过（KEYLAND_PLUGIN_PATH 在前）"]
                                            + plugin.problems))
                    continue
                }
                seen[plugin.manifest.name] = plugin.dir
                found.append(plugin)
            }
        }
        return found
    }

    /// 读一个插件目录。坏形状都收进 problems，不抛 —— 一个装歪的插件不该让 `plugin ls` 整个挂掉。
    public static func load(dir: URL, manifestURL: URL? = nil) -> Plugin {
        let murl = manifestURL ?? dir.appendingPathComponent("plugin.json")
        func broken(_ why: String) -> Plugin {
            Plugin(dir: dir,
                   manifest: PluginManifest(name: dir.lastPathComponent, label: dir.lastPathComponent,
                                            formats: [], hooks: [:], needsValue: [],
                                            timeout: PluginManifest.defaultTimeout),
                   problems: [why])
        }
        guard let data = try? Data(contentsOf: murl) else { return broken("读不出 \(murl.path)") }
        guard let json = try? JSON.parse(data) else { return broken("\(murl.path) 不是合法 JSON") }
        guard let obj = json.objectValue else { return broken("\(murl.path) 顶层得是对象") }

        var problems: [String] = []
        let name = obj["name"]?.stringValue ?? dir.lastPathComponent
        if name.range(of: "^[a-z0-9][a-z0-9._-]{0,31}$", options: .regularExpression) == nil {
            problems.append("名字「\(name)」不合规矩：小写字母/数字/._- 开头，最多 32 字符")
        }
        if name != dir.lastPathComponent {
            problems.append("名字「\(name)」和目录名「\(dir.lastPathComponent)」不一致 —— 认哪个都可能认错，改一边")
        }
        let label = obj["label"]?.stringValue ?? name
        let formats = (obj["formats"]?.arrayValue ?? []).compactMap { $0.stringValue }
        let timeout: Int
        if let t = obj["timeout"]?.intValue {
            guard (1...300).contains(t) else {
                return Plugin(dir: dir,
                              manifest: PluginManifest(name: name, label: label, formats: formats,
                                                       hooks: [:], needsValue: [],
                                                       timeout: PluginManifest.defaultTimeout),
                              problems: problems + ["timeout 只能 1-300 秒，收到 \(t)"])
            }
            timeout = t
        } else {
            timeout = PluginManifest.defaultTimeout
        }

        var hooks: [String: String] = [:]
        if let hookObj = obj["hooks"]?.objectValue {
            for (hook, v) in hookObj {
                guard PluginManifest.hookNames.contains(hook) else {
                    problems.append("不认识的钩子「\(hook)」（只认 \(PluginManifest.hookNames.joined(separator: "/"))）")
                    continue
                }
                guard let rel = v.stringValue, !rel.isEmpty, !rel.hasPrefix("/"), !rel.contains("..") else {
                    problems.append("钩子 \(hook) 的路径得是插件目录里的相对路径，不能是绝对路径或带 ..：\(v.stringValue ?? "?")")
                    continue
                }
                let script = dir.appendingPathComponent(rel)
                problems.append(contentsOf: checkScript(script, dir: dir, hook: hook))
                hooks[hook] = rel
            }
        }
        if hooks.isEmpty {
            problems.append("一个钩子都没声明（hooks 里要有 install / health 至少一个）")
        }
        var needsValue: [String] = []
        for v in obj["needs_value"]?.arrayValue ?? [] {
            guard let s = v.stringValue else { continue }
            if hooks[s] == nil {
                problems.append("needs_value 里的 \(s) 没在 hooks 里声明，白说")
                continue
            }
            needsValue.append(s)
        }
        let manifest = PluginManifest(name: name, label: label, formats: formats, hooks: hooks,
                                      needsValue: needsValue, timeout: timeout)
        return Plugin(dir: dir, manifest: manifest, problems: problems)
    }

    /// 脚本形态检查（见文件头第 ③ 条）。symlink 解开后还得在插件目录里 ——
    /// 链到外面去的脚本等于绕过"不越出目录"这句话。
    private static func checkScript(_ script: URL, dir: URL, hook: String) -> [String] {
        let fm = FileManager.default
        let real = URL(fileURLWithPath: (script.path as NSString).resolvingSymlinksInPath)
        let realDir = (dir.path as NSString).resolvingSymlinksInPath
        if !real.path.hasPrefix(realDir.hasSuffix("/") ? realDir : realDir + "/") {
            return ["钩子 \(hook) 的 \(script.lastPathComponent) 解开符号链接后跑到插件目录外了（\(real.path)）"]
        }
        guard let attrs = try? fm.attributesOfItem(atPath: real.path) else {
            return ["钩子 \(hook) 的脚本 \(script.lastPathComponent) 不存在"]
        }
        guard (attrs[.type] as? FileAttributeType) == .typeRegular else {
            return ["钩子 \(hook) 的 \(script.lastPathComponent) 不是普通文件"]
        }
        if let owner = attrs[.ownerAccountID] as? NSNumber, owner.intValue != Int(getuid()) {
            return ["钩子 \(hook) 的 \(script.lastPathComponent) 属主不是你（uid \(owner.intValue)）—— 谁改的它谁说了算，不跑"]
        }
        let perms = (attrs[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
        if perms & 0o022 != 0 {
            return ["钩子 \(hook) 的 \(script.lastPathComponent) 别人也能写（权限 \(String(perms, radix: 8))）—— 改成 755 或 700"]
        }
        if perms & 0o111 == 0 {
            return ["钩子 \(hook) 的 \(script.lastPathComponent) 没有可执行位（权限 \(String(perms, radix: 8))）"]
        }
        return []
    }

    // MARK: - 没装插件时的默认步骤

    /// 默认就是"输入"：provider 签发的东西本地造不出来（Tokens.swift 的规矩），
    /// 那就明说去对方那儿，然后要人贴回来。有插件且覆盖这个种类时才轮到插件说话。
    public static func defaultSteps(format: TokenFormat?, itemName: String?) -> [PluginStep] {
        if let format, format.issuer.isLocal {
            // 本地能造的东西没有"去申请"这一步：换新就是 rotate
            return [PluginStep(kind: .note,
                               label: "\(format.label) 本地能造，不用去申请：keyland rotate \(itemName ?? "NAME")",
                               url: nil, name: nil, prompt: nil, command: nil)]
        }
        var steps: [PluginStep] = []
        if let format {
            var note = "\(format.label) 只有 \(format.issuer.label) 能签发，本地造不出来"
            if let url = format.issuerURL { note += "：去 \(url) 重新签一条" }
            steps.append(PluginStep(kind: .note, label: note, url: nil, name: nil, prompt: nil, command: nil))
        }
        steps.append(PluginStep(kind: .input,
                                label: "把新值贴进来（回车后存进库里）",
                                url: nil, name: itemName, prompt: nil, command: nil))
        return steps
    }
}

// MARK: - 跑钩子

/// 调用方（CLI / job）用的执行器。无状态：一次调用一个子进程。
public struct PluginRunner: Sendable {
    public let plugins: [Plugin]

    public init(plugins: [Plugin]) { self.plugins = plugins }

    /// 该种类 + 该钩子的、可用的插件。声明了多个也只认查找顺序第一个（第二个同名的已经算 problem）。
    public func plugin(format: String?, hook: String) -> Plugin? {
        for p in plugins where p.usable && p.manifest.hooks[hook] != nil {
            if let format, !p.covers(format: format) { continue }
            return p
        }
        return nil
    }

    /// 生成方案（`generate` 钩子）：方案本身走插件 —— 内置的 Tokens 只是常见几种。
    /// 脚本回 `{"value":"…"}`；manifest 的 `formats` 声明它管哪些方案（声明了才出现在下拉里）。
    public func generate(format: String) throws -> String {
        guard let plugin = plugin(format: format, hook: "generate") else {
            throw KeylandError("没有插件提供生成方案 \(format)（插件要声明 generate 钩子 + formats）")
        }
        let payload: JSONValue = .object(["hook": .string("generate"), "format": .string(format)])
        let reply = try invoke(plugin: plugin, hook: "generate", payload: payload)
        guard let v = reply["value"]?.stringValue, !v.isEmpty else {
            throw KeylandError("插件 \(plugin.manifest.name) 的 generate 钩子没回 {\"value\":\"…\"}")
        }
        return v
    }

    /// 申请 / 续期步骤。没装插件 ⇒ 默认步骤（不抛：默认步骤本来就是正路）。
    /// 插件声明了 needs_value 而 `value` 是 nil ⇒ 抛错说清楚（不静默跑半个流程）。
    public func installSteps(item: Item?, format: TokenFormat?, reason: String,
                             value: String?) throws -> [PluginStep] {
        let formatID = format?.id
        guard let plugin = plugin(format: formatID, hook: "install") else {
            return Plugins.defaultSteps(format: format, itemName: item?.name)
        }
        if plugin.manifest.needsValue.contains("install"), value == nil {
            throw KeylandError("插件 \(plugin.manifest.name) 的 install 钩子要明文（manifest 里声明了 needs_value）："
                               + "明说给它才跑 —— keyland plugin steps \(item?.name ?? "NAME") --with-value")
        }
        let payload = request(hook: "install", plugin: plugin, reason: reason,
                              format: format, item: item, value: value)
        let reply = try invoke(plugin: plugin, hook: "install", payload: payload)
        guard let arr = reply["steps"]?.arrayValue, !arr.isEmpty else {
            throw KeylandError("插件 \(plugin.manifest.name) 的 install 钩子返回了空 steps —— "
                               + "要人贴值就给一条 {\"kind\":\"input\"}")
        }
        return try arr.map { try PluginStep.parse($0, where: "插件 \(plugin.manifest.name) 的 install 钩子") }
    }

    /// 健康检查。`values` 给明文（nil = 不给）；钩子要明文而没给 ⇒ 跳过并说明，不悄悄跑半个检查。
    /// 每个条目调一次，`item` 里只有元数据（名字/种类/提示/到期）—— 相不相关由钩子自己判：
    /// 按 token 种类筛就得先解密看值，而自动路径上不碰明文（文件头第 ① 条）。
    public func health(items: [Item], reason: String,
                       values: (Item) -> String?) -> [PluginHealth] {
        var out: [PluginHealth] = []
        for plugin in plugins {
            guard plugin.manifest.hooks["health"] != nil else { continue }
            guard plugin.usable else {
                out.append(PluginHealth(plugin: plugin.manifest.name, item: nil, state: .error,
                                        detail: "插件不可用：" + plugin.problems.joined(separator: "；")))
                continue
            }
            for item in items {
                let value = values(item)
                if plugin.manifest.needsValue.contains("health"), value == nil {
                    out.append(PluginHealth(plugin: plugin.manifest.name, item: item, state: .warn,
                                            detail: "要明文才能跑（needs_value），自动检查不递明文 —— 手跑就 "
                                                    + "keyland plugin health --name \(item.name) --with-value"))
                    continue
                }
                do {
                    let payload = request(hook: "health", plugin: plugin, reason: reason,
                                          format: nil, item: item, value: value)
                    let reply = try invoke(plugin: plugin, hook: "health", payload: payload)
                    guard let raw = reply["state"]?.stringValue, let state = PluginHealth.State(rawValue: raw) else {
                        out.append(PluginHealth(plugin: plugin.manifest.name, item: item, state: .error,
                                                detail: "health 钩子的 state 只认 ok/warn/error，收到 \(reply["state"].map { PluginStep.summarize($0) } ?? "null")"))
                        continue
                    }
                    out.append(PluginHealth(plugin: plugin.manifest.name, item: item, state: state,
                                            detail: reply["detail"]?.stringValue ?? "-"))
                } catch {
                    out.append(PluginHealth(plugin: plugin.manifest.name, item: item, state: .error,
                                            detail: "跑失败：\(error)"))
                }
            }
        }
        return out
    }

    /// 原始调用（`keyland plugin call` 用）：请求一发，stdout 原样回。
    public func call(plugin name: String, hook: String, item: Item?, reason: String,
                     value: String?) throws -> String {
        guard let plugin = plugins.first(where: { $0.manifest.name == name }) else {
            throw KeylandError("没有叫 \(name) 的插件（keyland plugin ls）")
        }
        guard plugin.usable else {
            throw KeylandError("插件 \(name) 不可跑：" + plugin.problems.joined(separator: "；"))
        }
        guard plugin.manifest.hooks[hook] != nil else {
            throw KeylandError("插件 \(name) 没有 \(hook) 钩子（它声明了 \(plugin.manifest.hooks.keys.sorted().joined(separator: "/"))）")
        }
        let payload = request(hook: hook, plugin: plugin, reason: reason,
                              format: nil, item: item, value: value)
        return try invokeRaw(plugin: plugin, hook: hook, payload: payload)
    }

    // MARK: - 内部


    /// 发给钩子的请求。
    private func request(hook: String, plugin: Plugin, reason: String,
                         format: TokenFormat?, item: Item?, value: String?) -> JSONValue {
        var obj: [String: JSONValue] = [
            "hook": .string(hook),
            "plugin": .string(plugin.manifest.name),
            "reason": .string(reason),
        ]
        if let format {
            var f: [String: JSONValue] = [
                "id": .string(format.id), "label": .string(format.label),
                "usage": .string(format.usage), "issuer": .string(format.issuer.label),
            ]
            if let url = format.issuerURL { f["issuer_url"] = .string(url) }
            obj["format"] = .object(f)
        }
        if let item {
            obj["item"] = .object([
                "name": .string(item.name), "project": .string(item.projectSlug),
                "env": .string(item.environment), "kind": .string(item.kind.rawValue),
                "version": .int(item.version),
                "expires_at": item.expiresAt.map { JSONValue.int($0) } ?? .null,
                "hint": item.publicHint.map { JSONValue.string($0) } ?? .null,
            ])
        }
        if let value { obj["value"] = .string(value) }
        return .object(obj)
    }

    private func invoke(plugin: Plugin, hook: String, payload: JSONValue) throws -> JSONValue {
        let text = try invokeRaw(plugin: plugin, hook: hook, payload: payload)
        guard let json = try? JSON.parse(text) else {
            throw KeylandError("插件 \(plugin.manifest.name) 的 \(hook) 钩子 stdout 不是 JSON：\(String(text.prefix(120)))")
        }
        return json
    }

    /// 起子进程跑钩子：请求走 stdin，响应走 stdout。超时杀、输出封顶、env 白名单。
    private func invokeRaw(plugin: Plugin, hook: String, payload: JSONValue) throws -> String {
        guard let script = plugin.script(for: hook) else {
            throw KeylandError("插件 \(plugin.manifest.name) 没声明 \(hook) 钩子")
        }
        let p = Process()
        p.executableURL = script
        p.arguments = []
        p.currentDirectoryURL = plugin.dir

        // env 白名单：脚本该看见的给它，别的不倒。特别是 KEYLAND_INSECURE_KEK_FILE ——
        // 那是文件 KEK 的路径，钩子没有任何理由拿到（要值走 needs_value + --with-value）。
        var env: [String: String] = [:]
        for k in ["PATH", "HOME", "USER", "SHELL", "LANG", "LC_ALL", "TMPDIR"] {
            if let v = ProcessInfo.processInfo.environment[k] { env[k] = v }
        }
        env["KEYLAND_PLUGIN_NAME"] = plugin.manifest.name
        env["KEYLAND_PLUGIN_HOOK"] = hook
        env["KEYLAND_PLUGIN_DIR"] = plugin.dir.path
        env["KEYLAND_HOME"] = plugin.dir.deletingLastPathComponent().deletingLastPathComponent().path
        p.environment = env

        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = stderr

        let cap = 1 << 20
        let outSink = PipeSink(cap: cap), errSink = PipeSink(cap: cap)
        let group = DispatchGroup()
        let reader = DispatchQueue(label: "keyland.plugin.read", attributes: .concurrent)
        func drain(_ h: FileHandle, _ sink: PipeSink) {
            group.enter()
            reader.async {
                defer { group.leave() }
                while true {
                    let chunk = h.availableData
                    if chunk.isEmpty { break }
                    sink.append(chunk)
                }
            }
        }
        drain(stdout.fileHandleForReading, outSink)
        drain(stderr.fileHandleForReading, errSink)

        // 写 stdin 也在后台：payload 带明文时可能超过管道缓冲区，前台写会和子进程死锁
        group.enter()
        reader.async {
            defer { group.leave() }
            stdin.fileHandleForWriting.write(Data(payload.serialized()))
            try? stdin.fileHandleForWriting.close()
        }

        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do {
            try p.run()
        } catch {
            group.wait()
            throw KeylandError("跑不起来 \(script.path)：\(error.localizedDescription)")
        }
        if exited.wait(timeout: .now() + .seconds(plugin.manifest.timeout)) == .timedOut {
            p.terminate()
            if exited.wait(timeout: .now() + .seconds(2)) == .timedOut {
                kill(p.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + .seconds(2))
            }
            group.wait()
            throw KeylandError("插件 \(plugin.manifest.name) 的 \(hook) 钩子 \(plugin.manifest.timeout) 秒没回来，杀掉了")
        }
        group.wait()
        let out = outSink.text
        let err = errSink.text
        let full = outSink.over
        if full {
            throw KeylandError("插件 \(plugin.manifest.name) 的 \(hook) 钩子输出超过 1 MiB，掐了")
        }
        guard p.terminationStatus == 0 else {
            let tail = err.split(separator: "\n").suffix(3).joined(separator: "｜")
            throw KeylandError("插件 \(plugin.manifest.name) 的 \(hook) 钩子退出码 \(p.terminationStatus)"
                               + (tail.isEmpty ? "" : "：\(tail)"))
        }
        return out
    }
}

// MARK: - 健康检查的公共出口

/// 到期扫描的插件侧。job 与 `keyland plugin health` 共用这一处 —— 同一件事两条路各写一遍，
/// 迟早两边不一致（§6.2）。
public enum HealthChecks {
    /// `values` 给明文（nil = 不给）。定期 job 一律 `{ _ in nil }`。
    public static func run(plugins: [Plugin], items: [Item], reason: String,
                           values: (Item) -> String?) -> [PluginHealth] {
        PluginRunner(plugins: plugins).health(items: items, reason: reason, values: values)
    }
}

// MARK: - 钩子输出的收集器

/// 后台线程往里写、跑完那侧读。超上限只记标记：杀子进程的路子上不抛错，
/// 统一等到收完再报（抛在读线程里没人接）。
private final class PipeSink: @unchecked Sendable {
    private let cap: Int
    private let lock = NSLock()
    private var buf = Data()
    private var overflowed = false

    init(cap: Int) { self.cap = cap }

    func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        let room = cap - buf.count
        if room <= 0 { overflowed = true; return }
        if chunk.count > room { overflowed = true }
        buf.append(chunk.prefix(room))
    }

    var text: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: buf, as: UTF8.self)
    }

    var over: Bool {
        lock.lock(); defer { lock.unlock() }
        return overflowed
    }
}
