import Foundation

// 插件市场 —— 照 Claude Code 的 marketplace 模式：
//
//   **市场 = 一个 GitHub 仓库**，仓库里 `.claude-plugin/marketplace.json`（兼容根目录
//   `marketplace.json`）列出插件的名字、描述和来源。来源四种写法：
//     - `./path/in/market-repo`        市场仓库内的相对路径（最常见）
//     - `github:owner/repo[/path]`     另一个 GitHub 仓库（也可以写成 {"github":"owner/repo"}）
//     - `https://…/`（目录基址）或 `https://….zip`
//     - `npm:` / `git+…`               **暂不支持**，明说，不静默装错
//
//   用户 `keyland plugin marketplace add owner/repo` 把市场加进自己的清单（存库 meta，
//   跟着库走），之后搜索、安装、更新。缺省市场是官方仓库，永远在兜底。
//   官方市场那份 `.claude-plugin/marketplace.json` 也兼容 Claude Code 的市场格式 ——
//   同一个仓库两边都能当市场用。

/// 市场里的一个插件条目。
public struct MarketPlugin: Sendable, Equatable {
    public let name: String
    public let description: String
    /// 原样的 source（解析交给 `Markets.resolveSource`）。
    public let source: String
    public let category: String
    public let version: String?
    public let marketID: String
}

/// 一个市场（一个仓库 + 它的 marketplace.json）。
public struct Market: Sendable, Equatable {
    public let id: String            // owner/repo 或 URL
    public let name: String
    public let description: String
    public let plugins: [MarketPlugin]
}

public enum Markets {
    /// 缺省市场（官方仓库）。仓库转 org 后 GitHub 对旧地址自动跳转，链接不断。
    public static let defaultMarket = "keyland-secret-manager/keyland"

    /// 已加的市场清单的 meta 键。
    static let registryKey = "plugin:markets"

    /// 我们的清单 + 缺省市场（去重，缺省垫底）。
    public static func registry(_ vault: Vault?) -> [String] {
        var list: [String] = []
        if let raw = try? vault?.metaValue(registryKey), let data = raw.data(using: .utf8),
           let arr = (try? JSON.parse(data))?.arrayValue {
            list = arr.compactMap { $0.stringValue }
        }
        if !list.contains(defaultMarket) { list.append(defaultMarket) }
        return list
    }

    /// 加/删市场。缺省市场不给删（它兜底）。
    public static func add(_ market: String, vault: Vault) throws {
        let clean = normalize(market)
        var list = registry(vault).filter { $0 != defaultMarket }
        guard !list.contains(clean) else { throw KeylandError("已经加过这个市场了：\(clean)") }
        list.append(clean)
        try vault.setMeta(registryKey, String(decoding: JSONValue.array(list.map { .string($0) }).serialized(),
                                             as: UTF8.self))
    }

    public static func remove(_ market: String, vault: Vault) throws {
        let clean = normalize(market)
        guard clean != defaultMarket else { throw KeylandError("缺省市场不给删（它兜底）") }
        let list = registry(vault).filter { $0 != clean && $0 != defaultMarket }
        try vault.setMeta(registryKey, String(decoding: JSONValue.array(list.map { .string($0) }).serialized(),
                                             as: UTF8.self))
    }

    /// `owner/repo` 保持原样；URL 去掉末尾 `/`。
    static func normalize(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        while t.hasSuffix("/") { t = String(t.dropLast()) }
        return t
    }

    // MARK: - 拉市场

    /// 拉一个市场的 `marketplace.json`。`owner/repo` 依次试 `.claude-plugin/marketplace.json`
    /// 和根目录 `marketplace.json`；URL 就用 URL 本身（`.json` 结尾）或补上这两个路径。
    public static func fetch(_ marketID: String) throws -> Market {
        let id = normalize(marketID)
        let candidates: [String]
        if id.hasPrefix("http://") || id.hasPrefix("https://") {
            candidates = id.hasSuffix(".json") ? [id] : [id + "/.claude-plugin/marketplace.json",
                                                        id + "/marketplace.json"]
        } else {
            let base = "https://raw.githubusercontent.com/\(id)/main"
            candidates = [base + "/.claude-plugin/marketplace.json", base + "/marketplace.json"]
        }
        var lastError = ""
        for url in candidates {
            guard let u = URL(string: url) else { continue }
            guard let data = try? PluginInstaller.download(u) else {
                lastError = "拉不到 \(url)"
                continue
            }
            guard let json = try? JSON.parse(data) else {
                lastError = "\(url) 不是 JSON"
                continue
            }
            return parseMarket(id: id, json: json)
        }
        throw KeylandError("市场 \(id) 的 marketplace.json 找不到（\(lastError)）")
    }

    static func parseMarket(id: String, json: JSONValue) -> Market {
        let name = json["name"]?.stringValue ?? id
        let desc = json["description"]?.stringValue ?? ""
        var plugins: [MarketPlugin] = []
        for p in json["plugins"]?.arrayValue ?? [] {
            guard let o = p.objectValue, let pname = o["name"]?.stringValue, !pname.isEmpty else { continue }
            // source 四种写法：字符串（相对路径 / github: / URL / npm: / git+）或 {"github":"owner/repo"}
            var src = ""
            if let s = o["source"]?.stringValue {
                src = s
            } else if let so = o["source"]?.objectValue {
                if let gh = so["github"]?.stringValue { src = "github:" + gh }
                else if let s = so["source"]?.stringValue { src = s }
            }
            guard !src.isEmpty else { continue }
            plugins.append(MarketPlugin(name: pname,
                                        description: o["description"]?.stringValue ?? "",
                                        source: src,
                                        category: o["category"]?.stringValue ?? "",
                                        version: o["version"]?.stringValue,
                                        marketID: id))
        }
        return Market(id: id, name: name, description: desc, plugins: plugins)
    }

    /// 所有市场（清单里的 + 缺省）。单个市场挂了不拖垮别人，坏的进 errors 让调用方说话。
    public static func list(_ vault: Vault?) -> (markets: [Market], errors: [String]) {
        var markets: [Market] = []
        var errors: [String] = []
        for id in registry(vault) {
            do { markets.append(try fetch(id)) }
            catch { errors.append("\(id)：\(error)") }
        }
        return (markets, errors)
    }

    /// 在所有市场里找一个插件（名字命中第一个；给 `plugin install NAME` 用）。
    public static func find(_ name: String, vault: Vault?) throws -> (plugin: MarketPlugin, source: String) {
        let (markets, errors) = list(vault)
        for m in markets {
            if let hit = m.plugins.first(where: { $0.name == name }) {
                return (hit, try resolveSource(hit))
            }
        }
        let hint = errors.isEmpty ? "" : "（这些市场拉不到：\(errors.joined(separator: "；"))）"
        throw KeylandError("市场里没有叫 \(name) 的插件\(hint)")
    }

    /// 把条目的 source 解析成装机用的来源（目录基址 `/` 结尾或 `.zip` URL）。
    public static func resolveSource(_ p: MarketPlugin) throws -> String {
        let s = p.source
        if s.hasPrefix("npm:") || s.hasPrefix("git+") {
            throw KeylandError("插件 \(p.name) 的来源是 \(s) —— npm / git+ 源暂不支持，先要 .zip 或仓库路径")
        }
        if s.hasPrefix("./") || s.hasPrefix("../") {
            // 市场仓库内的相对路径：只有 owner/repo 形状的市场能解析（URL 市场不认相对路径）
            guard !p.marketID.hasPrefix("http") else {
                throw KeylandError("市场 \(p.marketID) 里的相对路径来源解析不了（要 owner/repo 形状的市场）")
            }
            let rel = String(s.drop(while: { $0 == "." || $0 == "/" }))
            return "https://raw.githubusercontent.com/\(p.marketID)/main/\(rel)/"
        }
        if s.hasPrefix("github:") {
            let repo = String(s.dropFirst("github:".count))
            guard !repo.isEmpty else { throw KeylandError("github: 来源缺仓库：\(p.name)") }
            return "https://raw.githubusercontent.com/\(repo)/main/"
        }
        if s.hasPrefix("http://") || s.hasPrefix("https://") { return s }
        throw KeylandError("插件 \(p.name) 的来源看不懂：\(s)")
    }
}
